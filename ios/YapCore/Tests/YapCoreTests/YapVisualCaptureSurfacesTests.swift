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
        let left = try String(
            contentsOf: store.containerURL.appendingPathComponent("KeyboardIncoming/payload.json"),
            encoding: .utf8
        )
        XCTAssertFalse(left.contains("two"), "nothing of the text stays in the file")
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
        hold.drop(held.id)
        XCTAssertTrue(hold.isEmpty)
        XCTAssertGreaterThanOrEqual(YapCaptureUndo.uploadDelay, YapCaptureUndo.savedDuration)
    }

    func testLeavingTheScreenLetsNothingGo() {
        let pill = UUID(), page = UUID(), blocks = UUID()
        var hold = YapCaptureHold()
        hold.hold(pill, for: 4, now: now)
        hold.holdOpen(page)
        hold.beginEditing(blocks)
        hold.leave(now: now.addingTimeInterval(1))
        XCTAssertTrue(hold.isAway)
        let nextDay = now.addingTimeInterval(86_400)
        for id in [pill, page, blocks] {
            XCTAssertTrue(hold.isHeld(id, now: nextDay), "however long that is")
        }
        // Whatever says there that a pill or an editor is gone sends nothing off.
        XCTAssertFalse(hold.release(pill))
        XCTAssertFalse(hold.release(page))
        XCTAssertFalse(hold.endEditing(blocks))
        // One taken as Yap was leaving is held as well.
        let late = UUID()
        hold.hold(late, for: 4, now: nextDay)
        for id in [pill, page, blocks, late] { XCTAssertTrue(hold.isHeld(id, now: nextDay.addingTimeInterval(3_600))) }

        let left = hold.comeBack(now: nextDay)
        XCTAssertEqual(Set(left.keys), [pill, page, blocks, late])
        XCTAssertEqual(left[late], 4 + YapCaptureHold.slack)
        XCTAssertTrue(hold.isHeld(pill, now: nextDay))
        XCTAssertTrue(hold.release(pill))
    }

    func testAPillHasTheTimeItHadLeftOnceYapIsBack() {
        let id = UUID()
        var hold = YapCaptureHold()
        hold.hold(id, for: 4, now: now)
        hold.leave(now: now.addingTimeInterval(1))
        let back = now.addingTimeInterval(500)
        XCTAssertEqual(hold.comeBack(now: back), [id: 5])
        XCTAssertTrue(hold.isHeld(id, now: back.addingTimeInterval(4.9)))
        XCTAssertFalse(hold.isHeld(id, now: back.addingTimeInterval(5)))
    }

    func testAPhotoThatIsBeingCoveredIsHeldWhateverBecomesOfItsPill() {
        let id = UUID()
        var hold = YapCaptureHold()
        hold.holdOpen(id)
        hold.beginEditing(id)
        XCTAssertTrue(hold.isHeld(id, now: now.addingTimeInterval(3_600)), "placing blocks takes as long as it takes")
        XCTAssertFalse(hold.release(id))
        XCTAssertTrue(hold.isHeld(id))
        XCTAssertTrue(hold.endEditing(id))
        XCTAssertFalse(hold.endEditing(id), "once")
        // And opened from anywhere else, with no pill at all.
        hold.beginEditing(id)
        hold.leave(now: now)
        XCTAssertEqual(hold.comeBack(now: now), [:])
        XCTAssertTrue(hold.isHeld(id))
    }

    func testAPhotoThatCouldNotBeLockedWaitsForTheUsersWord() {
        let id = UUID()
        var hold = YapCaptureHold()
        hold.hold(id, for: 4, now: now)
        hold.keep(id, because: .lockFailed)
        XCTAssertFalse(hold.release(id), "its pill going sends nothing off")
        XCTAssertTrue(hold.isHeld(id, now: now.addingTimeInterval(86_400)))
        hold.settle(id)
        XCTAssertEqual(hold.reason(id), .lockFailed, "blocks are not the lock that was asked for")
        XCTAssertTrue(hold.letGo(id))
        XCTAssertFalse(hold.isHeld(id))
        XCTAssertFalse(hold.letGo(id), "once")
    }

    func testWhatIsHeldOutlastsYapBeingEnded() throws {
        let pill = moment(), page = moment(), blocks = moment(), failed = moment(), gone = UUID()
        for photo in [pill, page, blocks, failed] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        XCTAssertNil(try store.loadCaptureHold())
        var hold = YapCaptureHold()
        hold.hold(pill.id, for: 4, now: now)
        hold.hold(gone, for: 4, now: now)
        hold.holdOpen(page.id)
        hold.beginEditing(blocks.id)
        hold.keep(failed.id, because: .lockFailed)
        hold.leave(now: now)
        try store.saveCaptureHold(hold)

        let next = YapSharedStore(
            customContainerURL: store.containerURL, customDefaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            enableDarwinNotifications: false
        )
        var read = try XCTUnwrap(try next.loadCaptureHold())
        XCTAssertTrue(read.isAway, "nothing goes before Yap is in front of the user")
        XCTAssertEqual(read.sendable(next.pendingVisualMoments(), waitingRemovals: [], now: now.addingTimeInterval(86_400)), [])
        XCTAssertEqual(read.ids, [pill.id, page.id, blocks.id, failed.id], "and no photo that is no longer there")
        let later = now.addingTimeInterval(86_400)
        XCTAssertEqual(Set(read.comeBack(now: later).keys), [pill.id], "a pill runs out")
        for id in [page.id, blocks.id] { XCTAssertEqual(read.reason(id), .interrupted) }
        XCTAssertEqual(read.reason(failed.id), .lockFailed)
        XCTAssertEqual(read.sendable(next.pendingVisualMoments(), waitingRemovals: [], now: later.addingTimeInterval(86_400)).map(\.id), [pill.id])
        // One the Mac has as it is has nothing to wait for.
        next.markVisualMomentSynced(try XCTUnwrap(next.loadVisualMoments().first { $0.id == page.id }), at: now)
        XCTAssertNil(try next.loadCaptureHold()?.reason(page.id))
        // Covered now: that is what it was waiting for.
        read.settle(blocks.id)
        XCTAssertFalse(read.isHeld(blocks.id))
        // Ended a second time, it is still waiting.
        XCTAssertEqual(read.afterRelaunch(existing: [page.id]).reason(page.id), .interrupted)
    }

    private var holdFile: URL { store.containerURL.appendingPathComponent("yap.shared.captureHold.v1.json") }

    /// Yap's folder takes nothing new, as when the disk is full. What is in it can be read.
    private func fillTheDisk(_ isFull: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: isFull ? 0o500 : 0o700], ofItemAtPath: store.containerURL.path)
    }

    /// The hold as the app has it from its launch on.
    private func launched(_ store: YapSharedStore) -> YapCaptureHold {
        var hold = YapCaptureHold.unread
        store.keepCaptureHold(&hold)
        return hold
    }

    private func sent(_ hold: YapCaptureHold, _ store: YapSharedStore) -> [UUID] {
        hold.sendable(store.pendingVisualMoments(), waitingRemovals: [], now: now.addingTimeInterval(86_400)).map(\.id)
    }

    func testNothingGoesUntilWhatWasHeldHasBeenRead() throws {
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        XCTAssertTrue(YapCaptureHold.unread.isHeld(photo.id))
        XCTAssertEqual(sent(.unread, store), [])
        // No record at all is a record of nothing.
        let hold = launched(store)
        XCTAssertFalse(hold.isBlocked)
        XCTAssertEqual(sent(hold, store), [photo.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: holdFile.path))
    }

    func testARecordThatCannotBeMadeOutHoldsEveryPhotoThatWasNotSent() throws {
        var synced = moment()
        synced.syncedToMacAt = now
        let failed = moment(), other = moment()
        for photo in [synced, failed, other] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        for broken in ["", "{\"pills\":", "[]", "{\"kept\":[]}"] {
            try Data(broken.utf8).write(to: holdFile)
            var hold = launched(store)
            for photo in [failed, other] { XCTAssertEqual(hold.reason(photo.id), .recordLost, broken) }
            XCTAssertNil(hold.reason(synced.id), "the Mac has it")
            XCTAssertEqual(sent(hold, store), [], broken)
            XCTAssertFalse(hold.release(failed.id))
            // It was written anew, and says the same at the launch after.
            XCTAssertEqual(launched(try relaunched()).reason(other.id), .recordLost)
            // One by one, or all of them, and never by itself.
            XCTAssertTrue(hold.letGo(failed.id))
            XCTAssertEqual(sent(hold, store), [failed.id])
            XCTAssertEqual(hold.letGoOfLost(), [other.id])
            XCTAssertEqual(Set(sent(hold, store)), [failed.id, other.id])
        }
    }

    func testARecordThatCannotBeReadBlocksEverythingAndIsNotWrittenOver() throws {
        let photo = moment(), new = moment()
        for photo in [photo, new] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        // Something else in its place: reading it is an error, as it is before the first unlock.
        try FileManager.default.createDirectory(at: holdFile, withIntermediateDirectories: false)
        var hold = launched(store)
        XCTAssertEqual(hold.record, .unread)
        XCTAssertEqual(sent(hold, store), [])
        // A photo taken meanwhile is held, and its pill going sends nothing off.
        hold.hold(new.id, for: 4, now: now)
        store.keepCaptureHold(&hold)
        XCTAssertFalse(hold.release(new.id))
        XCTAssertEqual(sent(hold, store), [])
        // The iPhone's files can be read, and this one cannot: what it said is lost.
        store.keepCaptureHold(&hold, isUnlocked: true)
        XCTAssertEqual(hold.reason(photo.id), .recordLost)
        XCTAssertEqual(sent(hold, store), [])

        // It can be read after all: what it says counts, with what has been held since.
        try FileManager.default.removeItem(at: holdFile)
        var earlier = YapCaptureHold()
        earlier.keep(photo.id, because: .lockFailed)
        try store.saveCaptureHold(earlier)
        var later = YapCaptureHold.unread
        later.beginEditing(new.id)
        let next = try relaunched()
        next.keepCaptureHold(&later)
        XCTAssertEqual(later.record, .saved)
        XCTAssertEqual(later.reason(photo.id), .lockFailed)
        XCTAssertTrue(later.isEditing(new.id))
        XCTAssertEqual(launched(try relaunched()).ids, [photo.id, new.id])
    }

    func testAHoldThatCannotBeWrittenDownLetsNothingGo() throws {
        let failed = moment(), other = moment()
        for photo in [failed, other] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        var hold = launched(store)
        XCTAssertEqual(Set(sent(hold, store)), [failed.id, other.id])
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        hold.keep(failed.id, because: .lockFailed)
        XCTAssertThrowsError(try store.saveCaptureHold(hold))
        store.keepCaptureHold(&hold)
        XCTAssertEqual(hold.record, .unsaved)
        XCTAssertTrue(hold.isHeld(other.id))
        XCTAssertEqual(sent(hold, store), [])
        // A copy to Photos asks the same (`isHeld`), and letting go says no as well.
        XCTAssertFalse(hold.letGo(failed.id))
        XCTAssertEqual(sent(hold, store), [])
        hold.keep(failed.id, because: .lockFailed)
        store.keepCaptureHold(&hold)

        // Yap ended here: the next launch still knows, though the file never heard of it.
        XCTAssertFalse(FileManager.default.fileExists(atPath: holdFile.path))
        let next = launched(store)
        XCTAssertEqual(next.reason(failed.id), .lockFailed)
        XCTAssertEqual(sent(next, store), [])

        // Room again: only what is held is.
        try fillTheDisk(false)
        store.keepCaptureHold(&hold)
        XCTAssertEqual(hold.record, .saved)
        XCTAssertEqual(sent(hold, store), [other.id])
        XCTAssertEqual(launched(try relaunched()).reason(failed.id), .lockFailed, "from the file now")
    }

    // MARK: - Copies to Photos

    func testACopyOnItsWayToPhotosCannotBeMadeOnceBlocksAreBeingPlaced() throws {
        var settings = YapSettings()
        settings.saveSnapsToPhotos = true
        settings.privacyLockEnabled = false
        let gate = YapPhotoSaveGate(settings: { settings })
        var saves = YapMomentPhotoSaves(gate: gate)
        var hold = YapCaptureHold()
        let id = UUID(), other = UUID()
        let onItsWay = try XCTUnwrap(gate.begin()), others = try XCTUnwrap(gate.begin())
        saves.take(onItsWay, for: id)
        saves.take(others, for: other)
        // It has asked iOS and waits for the library to run it.
        XCTAssertNil(gate.refusal(for: onItsWay))

        XCTAssertEqual(hold.beginEditing(id, callingOff: &saves), onItsWay)
        XCTAssertTrue(hold.isHeld(id, now: now.addingTimeInterval(3_600)))
        var written: [String] = []
        // Before Done was tapped, before a single block was drawn.
        XCTAssertEqual(gate.performIfAuthorized(onItsWay) { written.append("original") }, .cancelled)
        XCTAssertNil(gate.performIfAuthorized(others) { written.append("other") })
        XCTAssertEqual(written, ["other"])
        // What the editor leaves has a ticket of its own, for when it is done.
        let next = try XCTUnwrap(saves.ticket(for: id))
        XCTAssertTrue(hold.endEditing(id))
        XCTAssertNil(gate.performIfAuthorized(next) { written.append("blocks") })
        XCTAssertEqual(written, ["other", "blocks"])
        // No copy was to be made: none comes of it.
        XCTAssertNil(hold.beginEditing(UUID(), callingOff: &saves))
    }

    private func photosGate(isHoldSaved: Bool) -> YapPhotoSaveGate {
        var settings = YapSettings()
        settings.saveSnapsToPhotos = true
        settings.privacyLockEnabled = false
        return YapPhotoSaveGate(settings: { [settings] in settings }, isHoldSaved: isHoldSaved)
    }

    func testAHoldThatCannotBeWrittenDownCallsOffEveryCopyToPhotosUntilItIs() throws {
        let gate = photosGate(isHoldSaved: false)
        var saves = YapMomentPhotoSaves(gate: gate)
        var hold = YapCaptureHold.unread
        let first = UUID(), second = UUID(), made = UUID()
        let tickets = try [first, second, made].map { id in
            let ticket = try XCTUnwrap(gate.begin(), "a photo taken now is copied later")
            saves.take(ticket, for: id)
            return ticket
        }
        var written: [String] = []
        // Not before what was held has been read.
        XCTAssertEqual(gate.performIfAuthorized(tickets[0]) { written.append("unread") }, .holdNotSaved)
        XCTAssertEqual(saves.keep(&hold, in: store), [])
        XCTAssertEqual(hold.record, .saved)
        for ticket in tickets { XCTAssertNil(gate.refusal(for: ticket), "on its way") }
        XCTAssertNil(gate.performIfAuthorized(tickets[2]) { written.append("made") })

        // Another photo is to be held, and that cannot be written.
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        hold.keep(UUID(), because: .lockFailed)
        XCTAssertEqual(Set(saves.keep(&hold, in: store)), Set(tickets), "whichever photo each is of")
        XCTAssertEqual(hold.record, .unsaved)
        for ticket in tickets { XCTAssertEqual(gate.performIfAuthorized(ticket) { written.append("old") }, .cancelled) }
        // Nor does a new ticket get through, one from the shutter included.
        let next = try [first, second].map { try XCTUnwrap(saves.ticket(for: $0)) }
        let shutter = try XCTUnwrap(gate.begin())
        for ticket in next + [shutter] {
            XCTAssertEqual(gate.refusal(for: ticket), .holdNotSaved)
            XCTAssertEqual(gate.performIfAuthorized(ticket) { written.append("new") }, .holdNotSaved)
        }
        XCTAssertNil(saves.ticket(for: made), "it is in Photos already")
        // Tried again in vain, and covered meanwhile: it keeps a ticket for when there is room.
        XCTAssertEqual(saves.keep(&hold, in: store), [])
        XCTAssertEqual(saves.supersede(second), next[1])
        let covered = try XCTUnwrap(saves.ticket(for: second))
        XCTAssertEqual(gate.performIfAuthorized(covered) { written.append("covered") }, .holdNotSaved)
        XCTAssertEqual(written, ["made"])

        // Written down: what was due goes, and what was called off stays called off.
        try fillTheDisk(false)
        XCTAssertEqual(saves.keep(&hold, in: store), [])
        XCTAssertEqual(hold.record, .saved)
        for ticket in tickets + [next[1]] { XCTAssertEqual(gate.performIfAuthorized(ticket) { written.append("old") }, .cancelled) }
        for ticket in [next[0], covered, shutter] { XCTAssertNil(gate.performIfAuthorized(ticket) { written.append("due") }) }
        XCTAssertEqual(written, ["made", "due", "due", "due"])
    }

    /// The library runs its change just as the hold is being written: it waits for what comes of it.
    func testNoCopyToPhotosIsMadeWhileTheHoldIsBeingWritten() throws {
        let gate = photosGate(isHoldSaved: true)
        let ticket = try XCTUnwrap(gate.begin())
        let asked = expectation(description: "asked"), seen = Seen()
        let isSaved = gate.settleHold {
            Thread.detachNewThread {
                if gate.performIfAuthorized(ticket, { seen.add([]) }) == .holdNotSaved { asked.fulfill() }
            }
            Thread.sleep(forTimeInterval: 0.1)
            XCTAssertEqual(seen.all.count, 0)
            return false
        }
        XCTAssertFalse(isSaved)
        wait(for: [asked], timeout: 5)
        XCTAssertEqual(seen.all.count, 0)
    }

    /// A save that is told no ends its ticket by itself, at whichever moment.
    func testASaveThatEndsAsTheHoldCannotBeWrittenDownIsStillMadeOnceItCan() throws {
        let gate = photosGate(isHoldSaved: true)
        let old = try XCTUnwrap(gate.begin()), made = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.performIfAuthorized(made) {})
        let renewed = try XCTUnwrap(gate.settleHold(renewing: [old, made]) { false })
        // With the write, and not after it: there is no moment at which the old one waits.
        XCTAssertEqual(gate.refusal(for: old), .cancelled)
        gate.finish(old)
        let next = try XCTUnwrap(renewed[old])
        XCTAssertNil(renewed[made], "it is in Photos already")
        XCTAssertEqual(gate.performIfAuthorized(next) { XCTFail("not yet") }, .holdNotSaved)
        XCTAssertNil(gate.settleHold(renewing: [next]) { true }, "nothing is called off")
        XCTAssertNil(gate.performIfAuthorized(next) {})
        XCTAssertEqual(gate.pendingCount, 0)
    }

    /// The same as the app has it: the save asks, is told no and is over on a thread of its own,
    /// while the hold is being written and right after.
    func testNoPhotoLosesItsCopyToASaveThatFindsOutByItself() throws {
        defer { try? fillTheDisk(false) }
        for round in 0..<60 {
            try fillTheDisk(false)
            let gate = photosGate(isHoldSaved: false)
            var saves = YapMomentPhotoSaves(gate: gate), hold = YapCaptureHold.unread
            XCTAssertEqual(saves.keep(&hold, in: store), [])
            let ids = (0..<4).map { _ in UUID() }, over = DispatchGroup()
            for id in ids {
                let ticket = try XCTUnwrap(gate.begin())
                saves.take(ticket, for: id)
                over.enter()
                Thread.detachNewThread {
                    // As in `YapVisualCaptureService.saveToPhotos`.
                    while gate.refusal(for: ticket) == nil {}
                    gate.finish(ticket)
                    over.leave()
                }
            }
            try fillTheDisk(true)
            hold.keep(UUID(), because: .lockFailed)
            XCTAssertEqual(saves.keep(&hold, in: store).count, ids.count)
            over.wait()
            try fillTheDisk(false)
            XCTAssertEqual(saves.keep(&hold, in: store), [])
            for id in ids {
                let next = try XCTUnwrap(saves.ticket(for: id), "round \(round)")
                XCTAssertNil(gate.performIfAuthorized(next) {}, "round \(round)")
            }
        }
    }

    func testACopyToPhotosIsGoodForOneVersionOfThePhoto() throws {
        var settings = YapSettings()
        settings.saveSnapsToPhotos = true
        settings.privacyLockEnabled = false
        let gate = YapPhotoSaveGate(settings: { settings })
        var saves = YapMomentPhotoSaves(gate: gate)
        let id = UUID(), other = UUID()
        let first = try XCTUnwrap(gate.begin()), untouched = try XCTUnwrap(gate.begin())
        saves.take(first, for: id)
        saves.take(untouched, for: other)

        // Covered while the first copy is with iOS: its bytes are from before the blocks.
        XCTAssertEqual(saves.supersede(id), first)
        var written: [String] = []
        XCTAssertEqual(gate.performIfAuthorized(first) { written.append("original") }, .cancelled)
        let second = try XCTUnwrap(saves.ticket(for: id))
        XCTAssertNotEqual(second, first)
        // The first save ending late does not take the second's place.
        saves.ended(first)
        XCTAssertEqual(saves.ticket(for: id), second)
        XCTAssertNil(gate.performIfAuthorized(second) { written.append("blocks") })
        XCTAssertEqual(written, ["blocks"])
        // It has been copied: nothing sends another one after it.
        XCTAssertEqual(saves.supersede(id), second)
        XCTAssertNil(saves.ticket(for: id))

        // Locked or deleted, there is no version to come.
        XCTAssertEqual(saves.callOff(other), untouched)
        XCTAssertNil(saves.ticket(for: other))
        XCTAssertEqual(gate.performIfAuthorized(untouched) { written.append("locked") }, .cancelled)
        XCTAssertEqual(written, ["blocks"])
        XCTAssertEqual(gate.pendingCount, 0)
    }

    func testACopyPrivacyLockCalledOffDoesNotComeBackWithTheBlocks() throws {
        var settings = YapSettings()
        settings.saveSnapsToPhotos = true
        settings.privacyLockEnabled = false
        let gate = YapPhotoSaveGate(settings: { settings })
        var saves = YapMomentPhotoSaves(gate: gate)
        let id = UUID()
        saves.take(try XCTUnwrap(gate.begin()), for: id)
        gate.setPrivacyLock(true)
        gate.setPrivacyLock(false)
        saves.supersede(id)
        XCTAssertNil(saves.ticket(for: id))
        XCTAssertEqual(gate.pendingCount, 0)
    }

    /// The Photos library as it runs a change: `performChanges`, with something happening right
    /// before its block and while it saves what the block asked for.
    private func save(
        _ ticket: YapPhotoSaveGate.Ticket, through gate: YapPhotoSaveGate, before: () throws -> Void = {},
        during: () throws -> Void = {}
    ) throws -> (wasRequested: Bool, why: YapPhotosSavePolicy.Refusal?) {
        try before()
        var wasRequested = false
        if let refusal = gate.performIfAuthorized(ticket, { wasRequested = true }) { return (wasRequested, refusal) }
        try during()
        defer { gate.finish(ticket) }
        return (wasRequested, gate.requestEnded(ticket))
    }

    func testWhatCallsACopyOffRightBeforeOrWhilePhotosSavesItIsSeen() throws {
        defer { try? fillTheDisk(false) }
        let ways: [(String, YapPhotosSavePolicy.Refusal, (inout YapCaptureHold, inout YapMomentPhotoSaves, YapPhotoSaveGate, UUID) throws -> Void)] = [
            ("blocks", .cancelled, { hold, saves, _, id in hold.beginEditing(id, callingOff: &saves) }),
            ("lock", .cancelled, { _, saves, _, id in saves.supersede(id) }),
            ("deletion", .cancelled, { _, saves, _, id in saves.callOff(id) }),
            ("everything", .cancelled, { _, saves, _, _ in saves.removeAll() }),
            ("Privacy Lock", .privacyLock, { _, _, gate, _ in gate.setPrivacyLock(true) }),
            ("no room for the hold", .holdNotSaved, { [store] hold, saves, _, _ in
                try self.fillTheDisk(true)
                hold.keep(UUID(), because: .lockFailed)
                _ = saves.keep(&hold, in: store!)
            }),
        ]
        for (name, reason, callOff) in ways {
            for isBefore in [true, false] {
                try fillTheDisk(false)
                let gate = photosGate(isHoldSaved: false)
                var saves = YapMomentPhotoSaves(gate: gate), hold = YapCaptureHold.unread
                _ = saves.keep(&hold, in: store)
                let id = UUID(), ticket = try XCTUnwrap(gate.begin())
                saves.take(ticket, for: id)
                let end = try save(
                    ticket, through: gate,
                    before: { if isBefore { try callOff(&hold, &saves, gate, id) } },
                    during: { if !isBefore { try callOff(&hold, &saves, gate, id) } }
                )
                // Before the block nothing is asked of the library. After it, it is known that the
                // photo is there and was not to be.
                XCTAssertEqual(end.wasRequested, !isBefore, name)
                XCTAssertEqual(end.why, isBefore ? .cancelled : reason, name)
                XCTAssertNil(gate.requestEnded(ticket), "\(name): said once")
            }
        }
    }

    func testACopyThatNothingCalledOffStays() throws {
        let gate = photosGate(isHoldSaved: true)
        var saves = YapMomentPhotoSaves(gate: gate), hold = YapCaptureHold()
        let id = UUID(), ticket = try XCTUnwrap(gate.begin()), other = try XCTUnwrap(gate.begin())
        saves.take(ticket, for: id)
        saves.take(other, for: UUID())
        let end = try save(ticket, through: gate, during: {
            // Another photo is being covered, and a hold is written down.
            hold.beginEditing(UUID(), callingOff: &saves)
            XCTAssertTrue(gate.settleHold { true })
        })
        XCTAssertTrue(end.wasRequested)
        XCTAssertNil(end.why)
        // Covered once Photos has it: that was a copy the user had asked for.
        XCTAssertEqual(hold.beginEditing(id, callingOff: &saves), ticket)
        XCTAssertNil(gate.requestEnded(ticket))
        // The first reason stands, and a photo does not get another copy for it.
        let late = try save(other, through: gate, during: {
            gate.callOff(other)
            gate.setPrivacyLock(true)
        })
        XCTAssertEqual(late.why, .cancelled)
        XCTAssertEqual(gate.pendingCount, 0)
    }

    private func write(_ leftover: YapPhotosLeftover) -> Bool {
        store.keepPhotosCopy(YapPhotosCopyRecord(id: leftover.id, leftover: leftover))
    }

    func testACopyThatStayedInPhotosIsRememberedUntilTheUserHasSeenToIt() throws {
        var left = YapPhotosLeftover(momentID: UUID(), assetID: "A/L0/001")
        let other = YapPhotosLeftover(momentID: UUID(), assetID: nil)
        XCTAssertTrue(write(left))
        XCTAssertTrue(write(other))
        XCTAssertEqual(try relaunched().photosLeftovers(), [left, other])
        left.isSeen = true
        XCTAssertTrue(write(left))
        XCTAssertTrue(store.keepPhotosCopy(YapPhotosCopyRecord(id: other.id, leftover: nil)))
        XCTAssertEqual(try relaunched().photosLeftovers(), [left])

        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        XCTAssertFalse(write(other))
        XCTAssertFalse(store.keepPhotosCopy(YapPhotosCopyRecord(id: left.id, leftover: nil)))
        XCTAssertEqual(try relaunched().photosLeftovers(), [left])
    }

    /// The Photos library, which counts what it was asked for, with something happening while it
    /// saves that. `isGone`: Yap may delete from it.
    private final class Library: @unchecked Sendable {
        var asked = 0, takenOut: [String?] = []
        var isGone = false
        var error: Error?
        var during: () throws -> Void = {}

        var whileTakingOut: () -> Void = {}

        func copy(
            _ id: UUID, under ticket: YapPhotoSaveGate.Ticket, at gate: YapPhotoSaveGate, in store: YapSharedStore
        ) async -> YapPhotosCopyEnd {
            await store.savePhotosCopy(of: id, under: ticket, at: gate, save: { ask in
                ask {
                    self.asked += 1
                    return "A/L0/001"
                }
                try self.during()
                if let error = self.error { throw error }
            }, takeOut: {
                self.takenOut.append($0)
                self.whileTakingOut()
                return self.isGone
            })
        }
    }

    func testPhotosIsNotAskedBeforeItIsOnDiskThatACopyMayBeThere() async throws {
        let gate = photosGate(isHoldSaved: true), library = Library(), id = UUID()
        let ticket = try XCTUnwrap(gate.begin())
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        let end = await library.copy(id, under: ticket, at: gate, in: store)
        XCTAssertEqual(library.asked, 0)
        XCTAssertEqual(end.why, "copy_not_recorded")
        XCTAssertNil(end.leftover)
        XCTAssertNil(end.unsaved)
        // The copy is due still, and made under the same ticket once there is room.
        XCTAssertTrue(end.isDue)
        try fillTheDisk(false)
        library.during = { [self] in
            // Yap ended here would find it, whatever became of the photo.
            let found = try relaunched().photosLeftovers()
            XCTAssertEqual(found.map(\.momentID), [id])
            XCTAssertEqual(found.first?.isUnsure, true)
            XCTAssertEqual(found.first?.isSeen, false)
            XCTAssertEqual(store.photosLeftovers(), [], "not while this run is at it")
        }
        let next = await library.copy(id, under: ticket, at: gate, in: store)
        XCTAssertEqual(library.asked, 1)
        XCTAssertNil(next.why)
        XCTAssertFalse(next.isDue)
        XCTAssertEqual(try relaunched().photosLeftovers(), [], "it stays, and nothing is said of it")
    }

    func testACopyThatWasCalledOffWhilePhotosSavedItOutlastsAFullDiskAndARelaunch() async throws {
        defer { try? fillTheDisk(false) }
        let ways: [(String, (inout YapMomentPhotoSaves, UUID) -> Void)] = [
            ("covered or locked", { saves, id in saves.supersede(id) }), ("deleted", { saves, id in saves.callOff(id) }),
        ]
        for (name, callOff) in ways {
            for isFull in [false, true] {
                let gate = photosGate(isHoldSaved: true), library = Library(), id = UUID()
                var saves = YapMomentPhotoSaves(gate: gate)
                let ticket = try XCTUnwrap(gate.begin())
                saves.take(ticket, for: id)
                library.during = { [self] in
                    callOff(&saves, id)
                    try fillTheDisk(isFull)
                }
                library.whileTakingOut = { [self] in
                    XCTAssertFalse(store.photosLeftovers().contains { $0.momentID == id }, "\(name): not said before that is known")
                    XCTAssertEqual(try? relaunched().photosLeftovers().contains { $0.momentID == id }, true, name)
                }
                let end = await library.copy(id, under: ticket, at: gate, in: store)
                XCTAssertEqual(library.takenOut, ["A/L0/001"], name)
                XCTAssertEqual(end.why, "cancelled", name)
                let left = try XCTUnwrap(end.leftover, "\(name): told of at once")
                XCTAssertEqual([left.assetID, end.unsaved?.leftover?.assetID], ["A/L0/001", isFull ? "A/L0/001" : nil], name)
                // Yap is ended here. It could not write what became of the copy, and says so.
                let found = try XCTUnwrap(try relaunched().photosLeftovers().first { $0.momentID == id }, name)
                XCTAssertEqual(found.id, left.id, name)
                XCTAssertEqual(found.isUnsure, isFull ? true : nil, name)
                XCTAssertFalse(found.isSeen, name)
                XCTAssertEqual(found.title, isFull ? "A Copy May Be in Photos" : "A Copy Is in Photos")
                // Not ended, it is written down with the next try.
                try fillTheDisk(false)
                if let unsaved = end.unsaved { XCTAssertTrue(store.keepPhotosCopy(unsaved)) }
                XCTAssertEqual(try relaunched().photosLeftovers().first { $0.momentID == id }, left, name)
            }
        }
    }

    func testNothingIsLeftOnDiskOfACopyThatIsNotInPhotos() async throws {
        struct Refused: Error {}
        let gate = photosGate(isHoldSaved: true)
        // Taken out again, refused by the library, and called off before it was asked.
        for way in 0..<3 {
            let library = Library(), ticket = try XCTUnwrap(gate.begin())
            library.isGone = true
            library.during = { if way == 0 { gate.callOff(ticket) } }
            if way == 1 { library.error = Refused() }
            if way == 2 { gate.callOff(ticket) }
            let end = await library.copy(UUID(), under: ticket, at: gate, in: store)
            XCTAssertNotNil(end.why)
            XCTAssertNil(end.leftover)
            XCTAssertNil(end.unsaved)
            XCTAssertEqual(library.asked, way == 2 ? 0 : 1)
            XCTAssertEqual(try relaunched().photosLeftovers(), [], "\(way)")
        }
        // That there is nothing to tell could not be written: to be tried again.
        defer { try? fillTheDisk(false) }
        let library = Library(), ticket = try XCTUnwrap(gate.begin())
        library.during = { [self] in try fillTheDisk(true) }
        let end = await library.copy(UUID(), under: ticket, at: gate, in: store)
        XCTAssertNil(end.why)
        try fillTheDisk(false)
        XCTAssertTrue(store.keepPhotosCopy(try XCTUnwrap(end.unsaved)))
        XCTAssertEqual(try relaunched().photosLeftovers(), [])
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
            mayImport: { true },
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
        // One that only grazes a line takes it as well, from any side.
        let grazes = [
            YapRedactionRect(x: 0, y: 0.3499, width: 1, height: 0.1), YapRedactionRect(x: 0, y: 0.2, width: 1, height: 0.1001),
            YapRedactionRect(x: 0.6999, y: 0.25, width: 0.2, height: 0.15), YapRedactionRect(x: 0, y: 0.25, width: 0.1001, height: 0.15),
        ]
        for graze in grazes {
            XCTAssertEqual(YapRedactionText.visible(lines, under: YapRedactionRecipe([graze])), "Launch plan\nShip Friday", "\(graze)")
        }
        // One that ends where the line begins covers nothing of it.
        let beside = YapRedactionRecipe([YapRedactionRect(x: 0.75, y: 0.25, width: 0.25, height: 0.15)])
        XCTAssertEqual(YapRedactionText.visible(lines, under: beside), "Launch plan\nSalary 120,000\nShip Friday")
        let edge = YapRedactionRect(x: 0.5, y: 0, width: 0.25, height: 1)
        XCTAssertFalse(edge.intersects(YapRedactionRect(x: 0.25, y: 0, width: 0.25, height: 1)))
        XCTAssertNil(YapRedactionText.visible(lines, under: YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 1)])))
    }

    /// Four digits at the end of a long line: a hundredth of it, and all that was meant.
    func testANarrowBlockOverAFewDigitsLeavesNoneOfTheirLine() throws {
        let card = line("Visa 4242 4242 4242 9311 exp 04/29", y: 0.3, x: 0.02, width: 0.96)
        let digits = YapRedactionRect(x: 0.5, y: 0.31, width: 0.02, height: 0.02)
        XCTAssertLessThan(digits.overlap(with: card.rect) / card.rect.area, 0.01)
        let recipe = YapRedactionRecipe([digits])
        XCTAssertEqual(recipe.rects, [digits])
        let visible = YapRedactionText.visible([line("Receipt", y: 0.1), card], under: recipe)
        XCTAssertEqual(visible, "Receipt")

        // Nor in the record, nor in what goes to the Mac.
        let photo = moment(text: "Receipt\nVisa 4242 4242 4242 9311 exp 04/29")
        store.addVisualMoment(photo, jpegData: Data("original".utf8))
        let covered = try XCTUnwrap(store.redactVisualMoment(
            id: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: visible
        ))
        XCTAssertEqual(YapMediaUploadRequest(moment: covered, jpegData: Data("blocks".utf8)).ocrText, "Receipt")
        let record = try Data(contentsOf: store.containerURL.appendingPathComponent("yap.shared.visualMoments.v1.json"))
        XCTAssertFalse(String(decoding: record, as: UTF8.self).contains("9311"))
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

    /// The store as the next launch finds it.
    private func relaunched() throws -> YapSharedStore {
        YapSharedStore(
            customContainerURL: store.containerURL, customDefaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            enableDarwinNotifications: false
        )
    }

    func testALockYapWasEndedInTheMiddleOfIsFinishedAtTheNextLaunch() throws {
        let mac = UUID()
        var board = moment(text: "Salary 120,000")
        board.uploadId = UUID()
        board.syncedToMacAt = now
        board.page = YapVisualPage(quad: .full, otherFilename: YapVisualMoment.imageFilename(for: UUID()))
        let other = moment()
        store.addVisualMoment(board, jpegData: Data("flat".utf8), otherJPEG: Data("whole".utf8))
        store.addVisualMoment(other, jpegData: Data("other".utf8))
        // Ended right after the record was written.
        let committed = try XCTUnwrap(store.commitLock(of: board.id, keys: keys, macs: [mac]))
        XCTAssertTrue(files.contains(board.imageFilename), "the photo from before is still there")
        XCTAssertTrue(store.loadPendingMediaRemovals().isEmpty)

        let next = try relaunched()
        XCTAssertTrue(try XCTUnwrap(next.loadVisualMoments().first { $0.id == board.id }).isLocked)
        XCTAssertTrue(next.finishProtectingVisualMoments())
        XCTAssertFalse(files.contains(board.imageFilename))
        XCTAssertFalse(files.contains(try XCTUnwrap(board.page?.otherFilename)))
        XCTAssertEqual(files, Set(try XCTUnwrap(committed.protection).filenames + [other.imageFilename]), "and nothing else went")
        XCTAssertEqual(next.visualMomentImageData(for: other), Data("other".utf8))
        let removal = try XCTUnwrap(next.loadPendingMediaRemovals().entries.first)
        XCTAssertEqual(removal.ids, [board.uploadId, board.id], "the version the Mac has, whose id the record no longer has")
        XCTAssertEqual(removal.macID, mac)
        XCTAssertEqual(removal.momentID, board.id)
        let settled = try XCTUnwrap(next.loadVisualMoments().first { $0.id == board.id })
        XCTAssertNil(settled.protection?.unfinished)
        XCTAssertEqual(next.visualMomentImageData(for: settled, access: open(board.id)), Data("flat".utf8))
        XCTAssertFalse(next.finishProtectingVisualMoments(), "once")
        XCTAssertEqual(next.loadPendingMediaRemovals().entries.count, 1)
    }

    func testARedactionYapWasEndedInTheMiddleOfIsFinishedAtTheNextLaunch() throws {
        let mac = UUID()
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("original".utf8))
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        let committed = try XCTUnwrap(store.commitRedaction(
            of: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil, macs: [mac]
        ))
        XCTAssertTrue(files.contains(photo.imageFilename))
        // The new version waits until the old one is on the list: the Mac drops both together.
        XCTAssertEqual(YapCaptureHold().sendable(store.pendingVisualMoments(), waitingRemovals: []), [])
        let next = try relaunched()
        XCTAssertTrue(next.finishProtectingVisualMoments())
        XCTAssertEqual(files, [committed.imageFilename, try XCTUnwrap(committed.protection?.original)])
        XCTAssertEqual(next.loadPendingMediaRemovals().ids(forMoment: photo.id), [photo.id])
        XCTAssertEqual(YapCaptureHold().sendable(next.pendingVisualMoments(), waitingRemovals: []).map(\.id), [photo.id])
        XCTAssertEqual(next.unredactedImageData(of: committed, access: open(photo.id)), Data("original".utf8))
    }

    // MARK: - Uploads That Were Begun

    /// A Mac that is asked, with what is done before it answers.
    private struct AskedMac: YapSyncTransport {
        var answer: @Sendable (YapHTTPRequest, YapSyncEndpoint) throws -> YapHTTPResponse
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try answer(request, endpoint)
        }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var macs: [Set<UUID>] = []
        func add(_ found: Set<UUID>) { lock.withLock { macs.append(found) } }
        var all: [Set<UUID>] { lock.withLock { macs } }
    }

    private let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)

    /// Sends `photo` to `mac`, which keeps it, and ends Yap before the answer is taken in. Returns
    /// what was on disk about it as the request arrived.
    @discardableResult
    private func sendAndEndYap(_ photo: YapVisualMoment, to mac: UUID) async throws -> [Set<UUID>] {
        let disk = try relaunched(), seen = Seen()
        let client = YapVisualMediaClient(transport: AskedMac { _, _ in
            seen.add(disk.mediaUploads(of: photo.id).macs)
            throw CancellationError()
        })
        _ = await client.upload(photo, jpegData: Data("photo".utf8), from: store, to: mac, candidates: [endpoint], token: "tok")
        return seen.all
    }

    func testAMacThatSavedAPhotoYapNeverHeardOfIsAskedToDropItOnceItIsLocked() async throws {
        let mac = UUID()
        var photo = moment()
        photo.uploadId = UUID()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let seen = try await sendAndEndYap(photo, to: mac)
        XCTAssertEqual(seen, [[mac]], "on disk before the Mac was sent anything")

        // The next launch, whose record of the photo says nothing of a Mac, and nobody who names one.
        let next = try relaunched()
        let read = try XCTUnwrap(next.loadVisualMoments().first)
        XCTAssertFalse(YapVisualMediaRemoval.macMayHave(read, wasSent: false))
        let locked = try XCTUnwrap(next.lockVisualMoment(id: photo.id, keys: keys))
        let removal = try XCTUnwrap(next.loadPendingMediaRemovals().entries.first)
        XCTAssertEqual(removal.macID, mac)
        XCTAssertEqual(Set(removal.ids), [photo.uploadId, photo.id])
        XCTAssertNil(locked.protection?.unfinished)
        // On one list and not on both.
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [])
    }

    func testTheSameForAPhotoThatIsCoveredAndForEveryVersionAndMacItWentTo() async throws {
        let first = UUID(), second = UUID()
        var photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await sendAndEndYap(photo, to: first)
        store.updateVisualMoment(id: photo.id) { $0.caption = "Plan" }
        photo = try XCTUnwrap(store.loadVisualMoments().first)
        let version = photo.uploadId
        // Another Mac is the primary now.
        try await sendAndEndYap(photo, to: second)
        store.updateVisualMoment(id: photo.id) { $0.caption = "Plan B" }

        let next = try relaunched()
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        // Ended once more, right after the record was written.
        XCTAssertNotNil(next.commitRedaction(of: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil, macs: []))
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [first, second], "until the other list has them")
        let last = try relaunched()
        XCTAssertTrue(last.finishProtectingVisualMoments())
        let removals = last.loadPendingMediaRemovals().entries
        XCTAssertEqual(Set(removals.map(\.macID)), [first, second])
        for removal in removals { XCTAssertTrue(Set([version, photo.id]).isSubset(of: removal.ids)) }
        XCTAssertEqual(last.mediaUploads(of: photo.id).macs, [])
    }

    func testAPhotoIsNotSentWhenWhereItGoesCannotBeWrittenDown() async throws {
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        let seen = Seen()
        let client = YapVisualMediaClient(transport: AskedMac { _, _ in
            seen.add([])
            return YapHTTPResponse(status: 200, body: Data())
        })
        let result = await client.upload(photo, jpegData: Data("photo".utf8), from: store, to: UUID(), candidates: [endpoint], token: "tok")
        XCTAssertEqual(result.outcome, .transientFailure(reason: "destination_not_recorded"))
        XCTAssertEqual(seen.all.count, 0)
    }

    func testAListOfUploadsThatCannotBeMadeOutNamesEveryPairedMac() throws {
        let macs = [UUID(), UUID()]
        let photo = moment(), other = moment()
        for photo in [photo, other] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        var state = store.loadSyncState()
        for mac in macs { state.upsertPairedMac(YapPairedMac(id: mac, macName: "Mac", lastHost: "mac.local"), makePrimary: mac == macs[0], now: now) }
        store.saveSyncState(state)
        try Data("{".utf8).write(to: store.containerURL.appendingPathComponent("yap.shared.mediaUploads.v1.json"))
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, Set(macs))
        // Begun anew it still says so, of photos that are not being sent as well.
        try store.rememberMediaUpload(of: photo, to: macs[0])
        XCTAssertEqual(store.mediaUploads(of: other.id).macs, Set(macs))
        XCTAssertNotNil(store.lockVisualMoment(id: other.id, keys: keys))
        XCTAssertEqual(Set(store.loadPendingMediaRemovals().entries.map(\.macID)), Set(macs))
        // One that is gone, and was not taken back, is with the next launch.
        store.deleteVisualMoment(id: photo.id)
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, Set(macs))
        XCTAssertTrue(store.finishProtectingVisualMoments())
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [])
        XCTAssertEqual(Set(store.loadPendingMediaRemovals().entries.filter { $0.momentID == photo.id }.map(\.macID)), Set(macs))
    }

    /// As `YapVisualCaptureService.keepHold` does it: the pass is cancelled as the hold turns out
    /// not to be on disk.
    func testAnUploadOnItsWayIsCalledOffAsTheHoldCannotBeWrittenDown() async throws {
        struct SlowMac: YapSyncTransport {
            let arrived: @Sendable () -> Void
            func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
                arrived()
                try await Task.sleep(for: .seconds(60))
                return YapHTTPResponse(status: 200, body: Data())
            }
        }
        let photo = moment(), mac = UUID()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        var saves = YapMomentPhotoSaves(gate: photosGate(isHoldSaved: false)), hold = YapCaptureHold.unread
        XCTAssertEqual(saves.keep(&hold, in: store), [])
        XCTAssertEqual(sent(hold, store), [photo.id])
        let onItsWay = expectation(description: "on its way")
        let store = try XCTUnwrap(self.store), endpoint = endpoint
        let pass = Task {
            await YapVisualMediaClient(transport: SlowMac { onItsWay.fulfill() })
                .upload(photo, jpegData: Data("photo".utf8), from: store, to: mac, candidates: [endpoint, endpoint], token: "tok")
        }
        await fulfillment(of: [onItsWay], timeout: 5)

        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        hold.keep(photo.id, because: .lockFailed)
        _ = saves.keep(&hold, in: store)
        XCTAssertEqual(hold.record, .unsaved)
        pass.cancel()
        let result = await pass.value
        XCTAssertFalse(result.outcome.didSave)
        XCTAssertEqual(sent(hold, store), [], "and no pass finds anything to send")
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [mac], "what the Mac got of it can still be taken back")

        try fillTheDisk(false)
        _ = saves.keep(&hold, in: store)
        XCTAssertTrue(hold.letGo(photo.id))
        XCTAssertEqual(sent(hold, store), [photo.id])
    }

    /// What happens to an upload while the Mac has it and has not answered.
    private final class OnItsWay: @unchecked Sendable {
        var upload: YapMediaUploadInFlight
        let happens: (inout YapMediaUploadInFlight) throws -> Void
        var error: Error?
        init(_ upload: YapMediaUploadInFlight, _ happens: @escaping (inout YapMediaUploadInFlight) throws -> Void) {
            self.upload = upload
            self.happens = happens
        }
        func run() { do { try happens(&upload) } catch { self.error = error } }
    }

    /// Sends `photo` as a pass does (`YapVisualMediaSync.uploadPending`) to a Mac that saves it and
    /// says so, with `during` happening before it answers. Returns what is made of the answer.
    private func send(
        _ photo: YapVisualMoment, to mac: UUID, answer: YapHTTPResponse? = nil, hold: () -> YapCaptureHold,
        during: @escaping (inout YapMediaUploadInFlight) throws -> Void
    ) async throws -> (upload: YapMediaUploadInFlight, end: YapMediaUploadEnd, outcome: YapMediaUploadOutcome) {
        let saved = Data("{\"saved\":true,\"id\":\"\(YapSyncID.string(from: photo.uploadId))\"}".utf8)
        let response = answer ?? YapHTTPResponse(status: 200, body: saved)
        let onItsWay = OnItsWay(YapMediaUploadInFlight(photo, to: mac), during)
        let client = YapVisualMediaClient(transport: AskedMac { _, _ in
            onItsWay.run()
            return response
        })
        let result = await client.upload(photo, jpegData: Data("photo".utf8), from: store, to: mac, candidates: [endpoint], token: "tok")
        if let error = onItsWay.error { throw error }
        let upload = onItsWay.upload
        return (upload, store.mediaUploadEnded(upload, outcome: result.outcome, hold: hold()), result.outcome)
    }

    /// Sends `photo` to `mac`, whose answer is taken in: it is there, and may stay.
    private func deliver(_ photo: YapVisualMoment, to mac: UUID) async throws {
        let sent = try await send(photo, to: mac, hold: { .init() }) { _ in }
        XCTAssertEqual(sent.end, .counts)
    }

    /// `callBackAll`: the hold could not be written, and the Mac's yes came all the same.
    func testAnUploadTheMacSavedAfterEverythingWasCalledBackIsTakenBack() async throws {
        let mac = UUID(), photo = moment(caption: "Plan")
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let sent = try await send(photo, to: mac, hold: { .init() }) { [store] in store!.callBackMediaUpload(&$0) }
        XCTAssertTrue(sent.outcome.didSave)
        XCTAssertEqual(sent.end, .takenBack)
        let removal = try XCTUnwrap(try relaunched().loadPendingMediaRemovals().entries.first)
        XCTAssertEqual([removal.momentID, removal.macID], [photo.id, mac])
        XCTAssertTrue(removal.ids.contains(photo.uploadId))
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [], "on the other list now")
        // It was not sent, and goes again once the Mac has dropped it: as a version of its own.
        let now = try XCTUnwrap(store.pendingVisualMoments().first)
        XCTAssertEqual(now.id, photo.id)
        XCTAssertNotEqual(now.uploadId, photo.uploadId)
        XCTAssertEqual(now.caption, "Plan")
        XCTAssertEqual(YapCaptureHold().sendable([now], waitingRemovals: [photo.id]), [])
    }

    func testAnUploadTheMacSavedIsTakenBackWhateverBecameOfThePhotoMeanwhile() async throws {
        let blocks = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        var hold = YapCaptureHold()
        // Nobody called it back: what the photo is by now is enough.
        let ways: [(String, (UUID) -> Void)] = [
            ("held", { hold.keep($0, because: .lockFailed) }),
            ("being covered", { hold.beginEditing($0) }),
            ("not written down", { _ in hold = .unread }),
            ("locked", { [store, keys] in _ = store!.lockVisualMoment(id: $0, keys: keys) }),
            ("covered", { [store] in
                _ = store!.redactVisualMoment(id: $0, recipe: blocks, flattened: Data("blocks".utf8), visibleText: nil, macs: [])
            }),
        ]
        for (name, change) in ways {
            hold = YapCaptureHold()
            let mac = UUID(), photo = moment()
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            let sent = try await send(photo, to: mac, hold: { hold }) { _ in change(photo.id) }
            XCTAssertEqual(sent.end, .takenBack, name)
            XCTAssertEqual(removals(store)[photo.id], [mac], name)
            XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [], name)
        }
        // One that is as it was counts, and so does one whose caption was changed.
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let sent = try await send(photo, to: UUID(), hold: { .init() }) { [store] _ in store!.updateVisualMoment(id: photo.id) { $0.caption = "Plan" } }
        XCTAssertEqual(sent.end, .counts)
        XCTAssertNil(removals(store)[photo.id])
    }

    func testThatACalledBackUploadIsToBeTakenBackIsOnDiskBeforeTheMacAnswers() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        _ = try await send(photo, to: mac, hold: { .init() }) { upload in
            self.store.callBackMediaUpload(&upload)
            // Yap is ended here, with the Mac's answer still to come.
            let queue = try self.relaunched().loadPendingMediaRemovals()
            XCTAssertEqual(queue.entries.map(\.macID), [mac])
            // Not asked while the photo is on its way: the Mac would keep it after dropping it.
            XCTAssertNil(queue.next(primaryMacID: mac, privacyLockEnabled: false, mediaSyncEnabled: true, inFlightMomentID: photo.id))
        }
    }

    func testACalledBackUploadThatCannotBeWrittenDownIsOwedAndNotForgotten() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        defer { try? fillTheDisk(false) }
        let sent = try await send(photo, to: mac, hold: { .unread }) { upload in
            // What keeps the hold from being written keeps this from it too.
            try self.fillTheDisk(true)
            self.store.callBackMediaUpload(&upload)
        }
        XCTAssertTrue(sent.outcome.didSave)
        XCTAssertEqual(sent.end, .owed)
        XCTAssertEqual(removals(store), [:])
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [mac], "a lock or a deletion still finds it")
        XCTAssertFalse(store.takeBackMediaUpload(sent.upload))
        try fillTheDisk(false)
        XCTAssertTrue(store.takeBackMediaUpload(sent.upload))
        XCTAssertEqual(removals(try relaunched()), [photo.id: [mac]])
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [])
    }

    func testWhetherAMacMayHaveAPhotoGoesByWhatIsKnownAndNotByWhatIsHoped() async throws {
        for outcome: YapMediaUploadOutcome in [
            .saved, .unreachable, .transientFailure(reason: "cancelled"), .transientFailure(reason: "http_503"), .transientFailure(reason: nil),
        ] { XCTAssertTrue(outcome.mayHaveArrived, outcome.diagnosticName) }
        for outcome: YapMediaUploadOutcome in [
            .vaultLocked, .rejected(reason: "tooLarge"), .unauthorized, .unsupported,
            .transientFailure(reason: "destination_not_recorded"), .transientFailure(reason: YapPrivateCoverError.diagnosticReason),
        ] { XCTAssertFalse(outcome.mayHaveArrived, outcome.diagnosticName) }
        // One the Mac turned down, and that is held by now, is not asked for.
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let sent = try await send(photo, to: UUID(), answer: YapHTTPResponse(status: 413, body: Data()), hold: { .unread }) { _ in }
        XCTAssertEqual(sent.end, .counts)
        XCTAssertEqual(removals(store), [:])
    }

    /// Everything the next run of Yap does about the Macs as it starts, with what was held.
    private func launch() throws -> (store: YapSharedStore, hold: YapCaptureHold) {
        let next = try relaunched()
        let hold = launched(next)
        next.finishProtectingVisualMoments(hold: hold)
        return (next, hold)
    }

    func testAnOwedRemovalOfAPhotoThatIsStillHereOutlastsYapBeingEnded() async throws {
        defer { try? fillTheDisk(false) }
        let blocks = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        let ways: [(String, (UUID) throws -> Void)] = [
            ("recalled", { _ in }),
            ("held", { [self] id in
                var hold = launched(store)
                hold.keep(id, because: .lockFailed)
                store.keepCaptureHold(&hold)
                XCTAssertEqual(hold.record, .saved)
            }),
            ("locked", { [self] id in XCTAssertNotNil(store.lockVisualMoment(id: id, keys: keys)) }),
            ("covered", { [self] id in
                XCTAssertNotNil(store.redactVisualMoment(
                    id: id, recipe: blocks, flattened: Data("blocks".utf8), visibleText: nil, macs: []
                ))
            }),
        ]
        for (name, become) in ways {
            let mac = UUID(), photo = moment()
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            let sent = try await send(photo, to: mac, hold: { .init() }) { upload in
                try self.blockRemovals(true)
                self.store.callBackMediaUpload(&upload)
                try become(photo.id)
            }
            XCTAssertTrue(sent.outcome.didSave, name)
            XCTAssertEqual(sent.end, .owed, name)

            // Ended, with that nowhere but in memory. The next run cannot write it either.
            let full = try launch()
            XCTAssertNil(removals(full.store)[photo.id], name)
            XCTAssertEqual(full.store.mediaUploads(of: photo.id).macs, [mac], name)
            XCTAssertEqual(full.store.calledBackMediaUploads().contains(photo.id), true, "\(name): does not go before")

            try blockRemovals(false)
            let next = try launch()
            XCTAssertEqual(removals(next.store)[photo.id], [mac], name)
            XCTAssertTrue(next.store.loadPendingMediaRemovals().ids(forMoment: photo.id).contains(photo.uploadId), name)
            XCTAssertEqual(next.store.mediaUploads(of: photo.id).macs, [], name)
            XCTAssertEqual(next.store.calledBackMediaUploads(), [], name)
            // Not one that was sent. Should it go again, it goes as another version.
            let now = try XCTUnwrap(next.store.loadVisualMoments().first { $0.id == photo.id })
            XCTAssertFalse(now.isSyncedToMac, name)
            XCTAssertNotEqual(now.uploadId, photo.uploadId, name)
            XCTAssertEqual(next.hold.isHeld(photo.id), name == "held", name)
            let before = next.store.loadPendingMediaRemovals()
            XCTAssertEqual(try launch().store.loadPendingMediaRemovals(), before, "\(name): once")
        }
    }

    /// Only the list of uploads tells: what a lock or blocks were to be followed by is lost.
    func testAPhotoAMacHasFromBeforeItsLockOrBlocksIsTakenBackAsYapStarts() async throws {
        let macs = [UUID(), UUID(), UUID()], photos = [moment(), moment(), moment()]
        for (photo, mac) in zip(photos, macs) {
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            let sent = try await send(photo, to: mac, hold: { .init() }) { _ in }
            XCTAssertEqual(sent.end, .counts)
            store.markVisualMomentSynced(photo, at: now)
        }
        XCTAssertFalse(try relaunched().finishProtectingVisualMoments(), "sent as they are, they stay")
        store.updateVisualMoment(id: photos[0].id, keepsSyncState: true) { $0.protection = YapVisualProtection(isLocked: true) }
        store.updateVisualMoment(id: photos[1].id, keepsSyncState: true) {
            $0.imageFilename = YapVisualMoment.imageFilename(for: UUID())
            $0.redaction = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 1)])
        }
        let next = try relaunched()
        // The third is held, and was sent before that: the user had let it go.
        var hold = YapCaptureHold()
        hold.keep(photos[2].id, because: .interrupted)
        XCTAssertTrue(next.finishProtectingVisualMoments(hold: hold))
        XCTAssertEqual(removals(next), [photos[0].id: [macs[0]], photos[1].id: [macs[1]]])
        XCTAssertEqual(next.loadVisualMoments().filter(\.isSyncedToMac).map(\.id), [photos[2].id])
        // With a version still to go it waits, and what the Mac has of it goes.
        next.updateVisualMoment(id: photos[2].id) { $0.caption = "Plan" }
        XCTAssertTrue(next.finishProtectingVisualMoments(hold: hold))
        XCTAssertEqual(removals(next)[photos[2].id], [macs[2]])
    }

    func testTheVersionWithBlocksThatWasSentStaysOnTheMac() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        let covered = try XCTUnwrap(store.redactVisualMoment(id: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil))
        let sent = try await send(covered, to: mac, hold: { .init() }) { [self] _ in
            // This run of Yap leaves alone what it is sending.
            XCTAssertFalse(store.finishProtectingVisualMoments())
        }
        XCTAssertEqual(sent.end, .counts)
        let next = try relaunched()
        XCTAssertFalse(next.finishProtectingVisualMoments())
        XCTAssertEqual(removals(next), [:])
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [mac])
    }

    func testAnOwedRemovalOutlastsClearTimeline() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        _ = try await send(photo, to: mac, hold: { .init() }) { upload in
            try self.blockRemovals(true)
            self.store.callBackMediaUpload(&upload)
        }
        XCTAssertTrue(store.clearVisualMoments())
        try blockRemovals(false)
        XCTAssertEqual(removals(try launch().store), [photo.id: [mac]])
    }

    /// `photo`, which `mac` has, with a caption that it does not have yet.
    private func syncedPhotoWithAnUpdate(on mac: UUID) async throws -> YapVisualMoment {
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await deliver(photo, to: mac)
        store.markVisualMomentSynced(photo, at: now)
        XCTAssertTrue(try XCTUnwrap(store.loadVisualMoments().first { $0.id == photo.id }).isSyncedToMac)
        return try XCTUnwrap(store.updateVisualMoment(id: photo.id) { $0.caption = "Plan" })
    }

    /// The two ways a photo goes from this iPhone and not from the Mac.
    private let leaving: [(String, (YapSharedStore) -> Void)] = [
        ("cleared", { $0.clearVisualMoments() }), ("pruned", { $0.pruneVisualMoments(maxCount: 0) }),
    ]

    /// The Mac drops every version of a photo it is asked to drop one of: with the photo gone from
    /// here, asking over an update that broke off would take the only copy.
    func testAnUpdateThatBrokeOffDoesNotTakeTheLastCopyFromTheMac() async throws {
        for (name, leave) in leaving {
            // It goes while the update is on its way, and Yap is ended before the Mac answers.
            let mac = UUID(), during = try await syncedPhotoWithAnUpdate(on: mac)
            _ = try await send(during, to: mac, hold: { .init() }) { [store] _ in
                leave(store!)
                XCTAssertEqual(store!.loadVisualMoments(), [], name)
                let next = try self.launch().store
                XCTAssertEqual(self.removals(next), [:], name)
                XCTAssertEqual(try self.launch().store.loadPendingMediaRemovals().entries, [], "\(name): nor later")
            }
            XCTAssertEqual(removals(store), [:], "\(name): nor once the Mac has answered")

            // Yap is ended first, and the photo goes in its next run.
            let before = try await syncedPhotoWithAnUpdate(on: mac)
            try await sendAndEndYap(before, to: mac)
            let next = try launch().store
            XCTAssertEqual(removals(next), [:], "\(name): it is here, and is sent again")
            XCTAssertEqual(next.pendingVisualMoments().map(\.uploadId), [before.uploadId], name)
            XCTAssertEqual(next.calledBackMediaUploads(), [], name)
            leave(next)
            let last = try launch().store
            XCTAssertEqual(removals(last), [:], name)
            XCTAssertEqual(last.mediaUploads(of: before.id).macs, [], "\(name): nothing left to remember")
        }
    }

    func testAnUpdateThatWasRecalledIsTakenBackAlsoWhenThePhotoHasGoneFromHere() async throws {
        let blocks = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        // As the app does it, and by what the photo is alone, with nobody having called it back.
        let ways: [(String, (inout YapMediaUploadInFlight) throws -> Void)] = [
            ("recalled", { [self] in store.callBackMediaUpload(&$0) }),
            ("held", { [self] upload in
                var hold = launched(store)
                hold.keep(upload.moment.id, because: .lockFailed)
                store.keepCaptureHold(&hold)
                XCTAssertEqual(hold.record, .saved)
            }),
            ("locked", { [self] upload in XCTAssertNotNil(store.lockVisualMoment(id: upload.moment.id, keys: keys)) }),
            ("covered", { [self] upload in
                XCTAssertNotNil(store.redactVisualMoment(
                    id: upload.moment.id, recipe: blocks, flattened: Data("blocks".utf8), visibleText: nil, macs: []
                ))
            }),
        ]
        defer { try? blockRemovals(false) }
        for (wayName, recall) in ways {
            for (leaveName, leave) in leaving {
                let name = "\(wayName), \(leaveName)", mac = UUID()
                let photo = try await syncedPhotoWithAnUpdate(on: mac)
                _ = try await send(photo, to: mac, hold: { .init() }) { [store] upload in
                    // What the Mac is to be asked cannot be written: only the list of uploads tells.
                    try self.blockRemovals(true)
                    try recall(&upload)
                    if wayName == "locked" || wayName == "covered" {
                        // These go once what they were to take back is written down, and not before.
                        leave(store!)
                        XCTAssertEqual(store!.loadVisualMoments().map(\.id), [photo.id], name)
                        try self.blockRemovals(false)
                        store!.finishProtectingVisualMoments()
                        leave(store!)
                    } else {
                        leave(store!)
                        XCTAssertNil(self.removals(store!)[photo.id], name)
                        try self.blockRemovals(false)
                    }
                    XCTAssertEqual(store!.loadVisualMoments(), [], name)
                    // Yap is ended here.
                    let next = try self.launch().store
                    XCTAssertEqual(self.removals(next)[photo.id], [mac], name)
                    XCTAssertTrue(next.loadPendingMediaRemovals().ids(forMoment: photo.id).contains(photo.uploadId), name)
                    XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [], name)
                }
            }
        }
    }

    /// Only the list of uploads tells of the Mac, and the record that says what the photo is goes.
    func testAPhotoThatIsLockedOrCoveredAsItGoesIsTakenBackFromTheMac() async throws {
        for (name, leave) in leaving {
            let mac = UUID()
            let locked = try await syncedPhotoWithAnUpdate(on: mac), covered = try await syncedPhotoWithAnUpdate(on: mac)
            let plain = try await syncedPhotoWithAnUpdate(on: mac)
            for photo in [locked, covered, plain] { try await sendAndEndYap(photo, to: mac) }
            store.updateVisualMoment(id: locked.id, keepsSyncState: true) { $0.protection = YapVisualProtection(isLocked: true) }
            store.updateVisualMoment(id: covered.id, keepsSyncState: true) {
                $0.imageFilename = YapVisualMoment.imageFilename(for: UUID())
                $0.redaction = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 1)])
            }
            leave(store)
            XCTAssertEqual(store.loadVisualMoments(), [], name)
            let found = removals(try launch().store)
            XCTAssertEqual(found[locked.id], [mac], name)
            XCTAssertEqual(found[covered.id], [mac], name)
            XCTAssertNil(found[plain.id], name)
        }
    }

    /// Nothing at all can be written in the folder as it is called back, and Yap is ended.
    func testARecallThatCouldNotBeWrittenToTheListIsStillKnownAfterwards() async throws {
        defer { try? fillTheDisk(false) }
        let suite = "yap-surfaces-\(UUID().uuidString)"
        func run() throws -> YapSharedStore {
            YapSharedStore(
                customContainerURL: store.containerURL, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                enableDarwinNotifications: false
            )
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        for (name, leave) in leaving {
            store = try run()
            let mac = UUID(), photo = try await syncedPhotoWithAnUpdate(on: mac)
            _ = try await send(photo, to: mac, hold: { .init() }) { upload in
                try self.fillTheDisk(true)
                self.store.callBackMediaUpload(&upload)
                let full = try run()
                full.finishProtectingVisualMoments()
                XCTAssertEqual(full.calledBackMediaUploads(), [photo.id], "\(name): does not go before")
                try self.fillTheDisk(false)
                leave(full)
                let next = try run()
                next.finishProtectingVisualMoments()
                XCTAssertEqual(self.removals(next)[photo.id], [mac], name)
                XCTAssertEqual(next.calledBackMediaUploads(), [], name)
            }
        }
    }

    func testAnUploadThatIsCalledBackRightBeforeItIsBegunIsNotForgotten() throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try blockRemovals(true)
        var upload = YapMediaUploadInFlight(photo, to: mac)
        store.callBackMediaUpload(&upload)
        try store.rememberMediaUpload(of: photo, to: mac)
        try blockRemovals(false)
        XCTAssertEqual(removals(try launch().store), [photo.id: [mac]])
    }

    /// The photo went first, with the Mac's copy to stay. That the hold of another one cannot be
    /// written after that (`callBackAll`) is not about it.
    func testWhatIsCalledBackAfterThePhotoWasClearedStaysOnTheMac() async throws {
        let mac = UUID(), photo = try await syncedPhotoWithAnUpdate(on: mac)
        let sent = try await send(photo, to: mac, hold: { .unread }) { [store] upload in
            XCTAssertTrue(store!.clearVisualMoments())
            store!.callBackMediaUpload(&upload)
        }
        XCTAssertEqual(sent.end, .counts)
        XCTAssertEqual(removals(store), [:])
        XCTAssertEqual(removals(try launch().store), [:])
    }

    // MARK: - Deletions

    private func removals(_ store: YapSharedStore) -> [UUID: Set<UUID>] {
        store.loadPendingMediaRemovals().entries.reduce(into: [:]) { $0[$1.momentID, default: []].insert($1.macID) }
    }

    func testADeletionIsWrittenDownForTheMacBeforeThePhotoGoes() async throws {
        let mac = UUID(), primary = UUID()
        var photo = moment()
        photo.uploadId = UUID()
        let unsent = moment()
        for photo in [photo, unsent] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        try await sendAndEndYap(photo, to: mac)

        // Ended between the two: the note is there, and so is the photo, to be deleted again.
        let ids = YapVisualMediaRemoval.ids(for: photo)
        XCTAssertEqual(store.queueMediaRemovals(of: ids, momentID: photo.id, from: [mac], kind: photo.kind), [mac])
        let next = try relaunched()
        next.finishProtectingVisualMoments()
        XCTAssertEqual(removals(next), [photo.id: [mac]])
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [mac], "that it broke off is no reason to take it off this one")

        // One whoever deletes it names, and one that only the list knows.
        XCTAssertTrue(next.deleteVisualMoment(photo, takingBackFrom: [primary]))
        XCTAssertEqual(next.loadVisualMoments().map(\.id), [unsent.id])
        XCTAssertEqual(removals(try relaunched()), [photo.id: [mac, primary]])
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [])
        for entry in next.loadPendingMediaRemovals().entries { XCTAssertTrue(Set(ids).isSubset(of: entry.ids)) }
        // One no Mac has costs no request.
        XCTAssertTrue(next.deleteVisualMoment(unsent, takingBackFrom: []))
        XCTAssertNil(removals(next)[unsent.id])
        XCTAssertEqual(files, [])
    }

    func testAPhotoStaysWhenItCannotBeWrittenDownThatTheMacIsToDropIt() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await sendAndEndYap(photo, to: mac)
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        XCTAssertFalse(store.deleteVisualMoment(photo, takingBackFrom: []))
        XCTAssertEqual(store.loadVisualMoments().map(\.id), [photo.id])
        XCTAssertEqual(files, [photo.imageFilename])
        XCTAssertEqual(store.mediaUploads(of: photo.id).macs, [mac])
        try fillTheDisk(false)
        XCTAssertTrue(store.deleteVisualMoment(photo, takingBackFrom: []))
        XCTAssertEqual(removals(store), [photo.id: [mac]])
    }

    func testAPhotoThatIsGoneWithItsMacStillOnTheListIsTakenBackAtTheNextLaunch() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await sendAndEndYap(photo, to: mac)
        // Gone, and Yap ended before anything else. It was the only one.
        store.deleteVisualMoment(id: photo.id)
        XCTAssertEqual(removals(store), [:])

        // As long as that cannot be written down, the list keeps it.
        let full = try relaunched()
        try fillTheDisk(true)
        defer { try? fillTheDisk(false) }
        full.finishProtectingVisualMoments()
        XCTAssertEqual(full.mediaUploads(of: photo.id).macs, [mac])
        try fillTheDisk(false)

        let next = try relaunched()
        XCTAssertTrue(next.finishProtectingVisualMoments())
        XCTAssertEqual(removals(next), [photo.id: [mac]])
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [])
        // And at the launch after, until the Mac has answered.
        let last = try relaunched()
        XCTAssertFalse(last.finishProtectingVisualMoments())
        XCTAssertEqual(last.loadPendingMediaRemovals().entries.map(\.ids), [[photo.id]])
    }

    func testPhotosWhoseRecordsAreLostAreNotTakenBackFromTheMac() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await sendAndEndYap(photo, to: mac)
        try Data("[{".utf8).write(to: store.containerURL.appendingPathComponent("yap.shared.visualMoments.v1.json"))
        let next = try relaunched()
        XCTAssertFalse(next.finishProtectingVisualMoments())
        XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [mac])
        // The next photo is written over them, and the Mac has the only copy of the last.
        next.addVisualMoment(moment(), jpegData: Data("new".utf8))
        XCTAssertFalse(next.finishProtectingVisualMoments())
        XCTAssertEqual(removals(next), [:])
    }

    func testPhotosThatMakeRoomOrAreClearedStayOnTheMac() async throws {
        let mac = UUID()
        let ways: [(String, (YapSharedStore) -> Void)] = [
            ("pruned", { $0.pruneVisualMoments(maxCount: 0) }), ("cleared", { $0.clearVisualMoments() }),
        ]
        for (name, remove) in ways {
            let photo = moment()
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            try await deliver(photo, to: mac)
            remove(store)
            XCTAssertEqual(store.loadVisualMoments(), [], name)
            let next = try relaunched()
            next.finishProtectingVisualMoments()
            XCTAssertEqual(removals(next), [:], name)
            XCTAssertEqual(next.mediaUploads(of: photo.id).macs, [], name)
        }
        // Said to stay, and still here as Yap was ended: deleting it takes it back all the same.
        let photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await deliver(photo, to: mac)
        try store.leaveMediaUploadsOnMac([photo.id])
        XCTAssertTrue(store.deleteVisualMoment(photo, takingBackFrom: []))
        XCTAssertEqual(removals(store), [photo.id: [mac]])
    }

    func testClearingStillTakesBackWhatALockWasToTakeBack() throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        XCTAssertNotNil(store.commitLock(of: photo.id, keys: keys, macs: [mac]))
        XCTAssertEqual(store.pruneVisualMoments(maxCount: 0), [], "not before that is written down")
        store.clearVisualMoments()
        XCTAssertEqual(removals(store), [photo.id: [mac]])
        XCTAssertEqual(store.loadVisualMoments(), [])
    }

    /// Only the list of what is to be taken back cannot be written: the records could be.
    private func blockRemovals(_ isBlocked: Bool) throws {
        let file = store.containerURL.appendingPathComponent("yap.shared.pendingMediaRemovals.v1.json")
        let aside = folder.appendingPathComponent("removals"), files = FileManager.default
        if isBlocked {
            if files.fileExists(atPath: file.path) { try files.moveItem(at: file, to: aside) }
            try files.createDirectory(at: file.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        } else {
            try files.removeItem(at: file)
            if files.fileExists(atPath: aside.path) { try files.moveItem(at: aside, to: file) }
        }
    }

    func testNothingIsClearedBeforeWhatALockOrBlocksWereToTakeBackIsWrittenDown() async throws {
        let mac = UUID()
        let locked = moment(), covered = moment(), plain = moment()
        for photo in [locked, covered, plain] {
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            try await deliver(photo, to: mac)
        }
        try blockRemovals(true)
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        XCTAssertNotNil(store.lockVisualMoment(id: locked.id, keys: keys))
        XCTAssertNotNil(store.redactVisualMoment(id: covered.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil))

        let next = try relaunched()
        let before = next.loadVisualMoments(), filesBefore = files
        XCTAssertFalse(next.clearVisualMoments())
        XCTAssertEqual(next.loadVisualMoments(), before)
        XCTAssertEqual(files, filesBefore)
        for photo in [locked, covered] {
            XCTAssertEqual(next.loadVisualMoments().first { $0.id == photo.id }?.protection?.unfinished?.macs, [mac])
        }
        let uploads = try JSONDecoder().decode(
            YapMediaUploadLedger.self,
            from: Data(contentsOf: store.containerURL.appendingPathComponent("yap.shared.mediaUploads.v1.json"))
        )
        XCTAssertEqual(uploads.entries.count, 3)
        XCTAssertTrue(uploads.entries.allSatisfy { $0.staysOnMac == nil }, "nor is any said to stay there")

        // Written down it can be, and then everything goes. The Mac keeps the one it was to keep.
        try blockRemovals(false)
        XCTAssertTrue(next.clearVisualMoments())
        XCTAssertEqual(next.loadVisualMoments(), [])
        XCTAssertEqual(files, [])
        let last = try relaunched()
        last.finishProtectingVisualMoments()
        XCTAssertEqual(removals(last), [locked.id: [mac], covered.id: [mac]])
    }

    func testClearingDoesNotLeaveAPhotoOnTheMacThatWasDeletedBefore() async throws {
        let mac = UUID(), deleted = moment(), other = moment()
        for photo in [deleted, other] {
            store.addVisualMoment(photo, jpegData: Data("photo".utf8))
            try await deliver(photo, to: mac)
        }
        // Yap was ended in the middle of a deletion, and it cannot be queued either.
        store.deleteVisualMoment(id: deleted.id)
        try blockRemovals(true)
        XCTAssertTrue(store.clearVisualMoments())
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(store.mediaUploads(of: deleted.id).macs, [mac], "still on the list")
        try blockRemovals(false)
        let next = try relaunched()
        XCTAssertTrue(next.finishProtectingVisualMoments())
        XCTAssertEqual(removals(next), [deleted.id: [mac]])
    }

    func testNothingIsClearedWhileTheRecordsCannotBeRead() async throws {
        let mac = UUID(), photo = moment()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        try await deliver(photo, to: mac)
        XCTAssertNotNil(store.commitLock(of: photo.id, keys: keys, macs: [mac]))
        let records = store.containerURL.appendingPathComponent("yap.shared.visualMoments.v1.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: records.path)
        let next = try relaunched(), filesBefore = files
        XCTAssertFalse(next.clearVisualMoments())
        XCTAssertEqual(files, filesBefore)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: records.path)
        let last = try relaunched()
        XCTAssertTrue(last.clearVisualMoments())
        XCTAssertEqual(removals(last), [photo.id: [mac]])
    }

    func testNoFileGoesBeforeTheRecordsWithoutItAreOnDisk() throws {
        let photo = moment(), clip = moment()
        for photo in [photo, clip] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        let before = store.loadVisualMoments(), filesBefore = files
        XCTAssertEqual(filesBefore.count, 2)
        let ways: [(String, (YapSharedStore) -> Bool)] = [
            ("deleted", { $0.deleteVisualMoment(id: photo.id) }),
            ("deleted, and taken back", { $0.deleteVisualMoment(photo, takingBackFrom: []) }),
            ("cleared", { $0.clearVisualMoments() }),
            ("pruned", { !$0.pruneVisualMoments(maxCount: 0).isEmpty }),
            ("changed", { store in store.updateVisualMoment(photo) }),
            // A photo that is not kept leaves nothing behind either.
            ("added", { $0.addVisualMoment(self.moment(), jpegData: Data("new".utf8)) }),
        ]
        for (name, change) in ways {
            // The photos' own folder can still be written to, and deleted from.
            try fillTheDisk(true)
            let isDone = change(store)
            try fillTheDisk(false)
            XCTAssertFalse(isDone, name)
            XCTAssertEqual(files, filesBefore, name)
            XCTAssertEqual(try relaunched().loadVisualMoments(), before, name)
        }
        XCTAssertTrue(store.deleteVisualMoment(id: photo.id))
        XCTAssertFalse(store.deleteVisualMoment(id: photo.id), "once")
        XCTAssertEqual(files, [clip.imageFilename])
        XCTAssertTrue(store.clearVisualMoments())
        XCTAssertEqual(files, [])
    }

    func testAnUploadThatIsCalledBackIsNotTriedAtTheNextAddress() async throws {
        let photo = moment(), seen = Seen()
        store.addVisualMoment(photo, jpegData: Data("photo".utf8))
        let store = try XCTUnwrap(self.store), endpoint = endpoint
        let task = Task {
            await YapVisualMediaClient(transport: AskedMac { _, _ in
                seen.add([])
                // Called back while the first address is being tried, which then does not answer.
                withUnsafeCurrentTask { $0?.cancel() }
                throw YapPeerSyncError.unreachable("gone")
            }).upload(photo, jpegData: Data("photo".utf8), from: store, to: UUID(), candidates: [endpoint, endpoint], token: "tok")
        }
        let result = await task.value
        XCTAssertEqual(result.outcome, .transientFailure(reason: "cancelled"))
        XCTAssertEqual(seen.all.count, 1)
    }

    func testALockLeavesNothingToFinishAndAsksOnlyTheMacsThatMayHaveIt() throws {
        let sent = moment(), kept = moment()
        let mac = UUID()
        for photo in [sent, kept] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        let first = try XCTUnwrap(store.lockVisualMoment(id: sent.id, keys: keys, macs: [mac]))
        let second = try XCTUnwrap(store.lockVisualMoment(id: kept.id, keys: keys))
        XCTAssertNil(first.protection?.unfinished)
        XCTAssertNil(second.protection?.unfinished)
        XCTAssertTrue(files.allSatisfy { $0.hasSuffix(".sealed") })
        XCTAssertEqual(store.loadPendingMediaRemovals().entries.map(\.momentID), [sent.id])
        XCTAssertFalse(store.finishProtectingVisualMoments())
    }

    func testANoteOfWhatIsLeftNeverDeletesAFileThatIsNeeded() throws {
        let photo = moment(), other = moment()
        for photo in [photo, other] { store.addVisualMoment(photo, jpegData: Data("photo".utf8)) }
        var locked = try XCTUnwrap(store.lockVisualMoment(id: photo.id, keys: keys))
        let outside = store.containerURL.appendingPathComponent("keep.json")
        try Data("{}".utf8).write(to: outside)
        let sealed = try XCTUnwrap(locked.protection?.photo)
        locked.protection?.unfinished = YapVisualUnfinished(files: [other.imageFilename, sealed, "../keep.json"])
        store.updateVisualMoment(locked)
        XCTAssertTrue(store.finishProtectingVisualMoments())
        XCTAssertNotNil(store.visualMomentImageData(for: other))
        XCTAssertNotNil(store.visualMomentImageData(for: locked, access: open(photo.id)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertNil(store.loadVisualMoments().first { $0.id == photo.id }?.protection?.unfinished)
    }

    func testThePhotoFromBeforeItsBlocksTakesAGrantOfItsOwn() {
        var photo = moment()
        var access = YapMomentAccess()
        XCTAssertTrue(access.allowsOriginal(of: photo), "without blocks there is nothing under any")
        photo.redaction = YapRedactionRecipe([YapRedactionRect(x: 0, y: 0, width: 1, height: 0.5)])
        XCTAssertTrue(access.allows(photo), "its page is open")
        XCTAssertFalse(access.allowsOriginal(of: photo), "which does not say that the original may be shown")
        access.grant(photo.id)
        XCTAssertTrue(access.allowsOriginal(of: photo))
        // Yap left the screen while it was being decoded.
        access.closeAll()
        XCTAssertFalse(access.allowsOriginal(of: photo))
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
        assertInOrder(["camera.capturePhoto {", "YapHaptics.camera(feel.shutter)", "shutterFlash = true", "} _: { data in"], in: shoot)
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
        assertInOrder(["guard hold.release(id) else { return }", "sendOff(id)"], in: release)
        assertInOrder(["copyToPhotos(id)", "uploadPendingSoon("], in: try block(service, "private func sendOff(_ id: UUID) {"))
        // As it is by then, and not as it was taken.
        assertInOrder(
            ["!current.isLocked", "store.visualMomentImageData(for: current)", "saveToPhotos("],
            in: try block(service, "private func copyToPhotos(_ id: UUID) {")
        )

        let sync = try code("Yap/Services/YapVisualMediaSync.swift")
        XCTAssertEqual(sync.components(separatedBy: "store.pendingVisualMoments()").count - 1, 1, "asked in one place")
        assertInOrder(
            ["let hold = captureHold()", "store.loadPendingMediaRemovals()", "hold.sendable(store.pendingVisualMoments(), waitingRemovals: waiting)"],
            in: try block(sync, "private func sendable() -> [YapVisualMoment] {")
        )
    }

    func testLeavingTheScreenSendsNothingOffAndWhatIsHeldIsReadBeforeAnythingIsSent() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let leaves = try block(service, "NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)\n            .sink { [weak self] _ in")
        XCTAssertTrue(leaves.contains("self.hold.leave()"))
        for sends in ["releaseCapture", "sendOff", "uploadPendingSoon", "copyToPhotos"] {
            XCTAssertFalse(leaves.contains(sends), sends)
        }
        let attach = try block(service, "func attach(to app: YapAppModel) {")
        assertInOrder(["readHold()", "mediaSync.captureHold = {", "finishProtecting()", "mediaSync.takeBackPending()"], in: attach)
        // Unread, unreadable or not written down, everything is held.
        XCTAssertTrue(try block(service, "@Published private(set) var hold = YapCaptureHold.unread {").contains("keepHold()"))
        let keeps = try block(service, "private func keepHold() {")
        // Not written down: what is on its way is called off, all of it, and before anything else.
        assertInOrder(["momentPhotoSaves.keep(&next, in: store, isUnlocked:", "hold = next", "guard hold.record != before"], in: keeps)
        let unsaved = try block(keeps, "if hold.record == .unsaved {")
        assertInOrder(["calledOff.forEach { stopPhotoSave($0) }", "mediaSync.callBackAll()"], in: unsaved)
        assertInOrder(["if hold.record == .unsaved {", "guard !hold.isBlocked else { return }", "finishProtecting()", "copyWhatIsDue()", "uploadPendingSoon("], in: keeps)
        XCTAssertFalse(service.contains("store.keepCaptureHold("), "the gate hears of it every time")
        XCTAssertTrue(service.contains("YapPhotoSaveGate(settings: { store.loadSettings() }, isHoldSaved: false)"))
        let all = try block(try code("Yap/Services/YapVisualMediaSync.swift"), "func callBackAll() {")
        for stops in ["scheduled?.cancel()", "running?.cancel()", "uploadAgainWhenDone = false"] { XCTAssertTrue(all.contains(stops), stops) }
        assertInOrder(["guard !hold.isHeld(id) else { return }", "copyToPhotos(id)"], in: try block(service, "private func sendOff(_ id: UUID) {"))
        XCTAssertFalse(try code("Yap/Services/YapVisualMediaSync.swift").contains("YapCaptureHold()"))

        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(try block(camera, "private func open(_ moment: YapVisualMoment) {").contains("visual.holdOpenCapture(moment.id)"))
        XCTAssertFalse(camera.contains("15 * 60"))
        assertInOrder(["visual.hold.isAway { return }", "dropNotice()"], in: try block(camera, "private func dismissNotice(after seconds: TimeInterval) {"))
        // Held from the tap on Redact on, and until the editor is gone, however it goes.
        let page = try code("Yap/Services/YapMediaViewerModel.swift")
        assertInOrder(["visual.beginEditing(moment.id)", "Task {"], in: try block(page, "func startRedacting(_ moment: YapVisualMoment) {"))
        XCTAssertTrue(try block(page, "private(set) var redacting: UIImage? {").contains("if redacting == nil { endHoldForBlocks() }"))
        XCTAssertTrue(try block(page, "func closed() {").contains("endHoldForBlocks()"))
    }

    func testACopyToPhotosIsCalledOffBeforeAPhotoIsCoveredLockedOrDeleted() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        // As the editor opens, and not as Done is tapped.
        let begins = try block(service, "func beginEditing(_ id: UUID) {")
        assertInOrder(["stopPhotoSave(next.beginEditing(id, callingOff: &momentPhotoSaves))", "hold = next", "mediaSync.callBack(id)"], in: begins)
        assertInOrder(
            ["beginEditing(moment.id)", "YapPageVision.paint(", "store.redactVisualMoment("],
            in: try block(service, "func redact(_ moment: YapVisualMoment, with recipe: YapRedactionRecipe) async -> Bool {")
        )
        assertInOrder(
            ["supersedePhotoSave(of: moment.id)", "mediaSync.callBack(moment.id)", "store.lockVisualMoment(", "cancelPhotoSave(of: moment.id)"],
            in: try block(service, "func lock(_ moment: YapVisualMoment) -> Bool {")
        )
        assertInOrder(["cancelPhotoSave(of: moment.id)", "guard store.deleteVisualMoment(", "return false", "dropHold(moment.id)"], in: try block(service, "private func remove(_ moment: YapVisualMoment) -> Bool {"))
        XCTAssertTrue(try block(service, "func delete(_ moment: YapVisualMoment) -> Bool {").contains("return remove(moment)"))
        // What is held stays held when they could not be cleared.
        let clears = try block(service, "func clearTimelinePhotos() -> Bool {")
        assertInOrder(["cancelPhotoSave(of: $0.id)", "guard store.clearVisualMoments() else {", "return false", "dropHold(moment.id)", "mediaSync.takeBackPending()"], in: clears)
        XCTAssertEqual(clears.components(separatedBy: "dropHold(").count - 1, 1)
        // The gate is what makes the request, and it is asked with the ticket (`savePhotosCopy`).
        XCTAssertTrue(service.contains("store.savePhotosCopy(of: momentID, under: ticket, at: gate"))
    }

    func testACopyThatPhotosSavedAllTheSameIsTakenOutOrTheUserIsTold() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let adds = try block(service, "        store: YapSharedStore\n    ) async -> YapPhotosCopyEnd {")
        // Asked inside the library's block, in one step with the request, and again once it is done.
        // That the copy is there is on disk before it is taken out.
        assertInOrder([
            "store.savePhotosCopy(of: momentID, under: ticket, at: gate", "performChanges {", "ask {", "PHAssetCreationRequest.forAsset()",
            "placeholderForCreatedAsset?.localIdentifier", "takeOut: takeOutOfPhotos",
        ], in: adds)
        let ends = try block(service, "private func photoSaveEnded(_ ticket: YapPhotoSaveGate.Ticket, _ end: YapPhotosCopyEnd) {")
        // The user is told at once, whatever could be written down, and that is tried again.
        assertInOrder(["photosLeftovers.append(leftover) }", "tellOfPhotosLeftovers()", "if let unsaved = end.unsaved { keepPhotosCopy(unsaved) }"], in: ends)
        let back = try block(service, "NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)\n            .sink { [weak self] _ in")
        assertInOrder(["copyWhatIsDue()", "readPhotosLeftovers()", "tellOfPhotosLeftovers()"], in: back)
        XCTAssertTrue(service.contains("if !end.isDue { gate.finish(ticket) }"))
        XCTAssertTrue(service.contains("store.finishProtectingVisualMoments(hold: hold)"))
        XCTAssertEqual(service.components(separatedBy: "PHAssetCreationRequest").count - 1, 1)
        // Yap says it never reads the library: it looks whether it may, and never asks to.
        let takesOut = try block(service, "private nonisolated static func takeOutOfPhotos(_ assetID: String?) async -> Bool {")
        assertInOrder(["authorizationStatus(for: .readWrite)", "else { return false }", "PHAsset.fetchAssets(", "PHAssetChangeRequest.deleteAssets(assets)"], in: takesOut)
        XCTAssertFalse(service.contains("requestAuthorization(for: .readWrite)"))
        XCTAssertTrue(try String(contentsOf: ios.appendingPathComponent("Yap/Info.plist"), encoding: .utf8).contains("NSPhotoLibraryUsageDescription"))
        XCTAssertTrue(try block(try code("Yap/Views/YapMomentInspector.swift"), "private func content(_ moment: YapVisualMoment) -> some View {").contains("leftoverCard(moment, leftovers)"))
    }

    func testAnUploadThatWasCalledBackCountsForNothingWhateverTheMacSays() throws {
        let sync = try code("Yap/Services/YapVisualMediaSync.swift")
        let pass = try block(sync, "private func uploadPending() async {")
        assertInOrder([
            "inFlight = started", "await client.upload(", "let upload = inFlight ?? started", "inFlight = nil",
            "store.mediaUploadEnded(upload, outcome: outcome, hold: captureHold())", "if end != .counts {",
            "owed.append(upload)", "takeBackPending()", "continue", "planner.settle(",
        ], in: pass)
        // Written down as it is called back, and before the pass is cancelled.
        assertInOrder(["callBackInFlight()", "running?.cancel()"], in: try block(sync, "func callBackAll() {"))
        assertInOrder(["callBackInFlight()", "running?.cancel()"], in: try block(sync, "func callBack(_ id: UUID) {"))
        XCTAssertTrue(try block(sync, "private func callBackInFlight() {").contains("store.callBackMediaUpload(&upload)"))
        // What could not be written is tried again, and nothing of the photo goes before.
        assertInOrder(["owed.removeAll { store.takeBackMediaUpload($0) }", "guard removalPass == nil"], in: try block(sync, "func takeBackPending() {"))
        XCTAssertTrue(try block(sync, "private func sendable() -> [YapVisualMoment] {").contains(".union(owed.map(\\.moment.id))"))
        XCTAssertTrue(try block(sync, "private func sendable() -> [YapVisualMoment] {").contains(".union(store.calledBackMediaUploads())"))
    }

    func testADeletionThatFailedSaysSoWhereverItWasAskedFor() throws {
        for path in ["Yap/Views/AmbientTimelineRows.swift"] {
            for line in try code(path).components(separatedBy: .newlines) where line.contains("visual.delete(") {
                XCTAssertTrue(
                    ["deleteFailed = !visual.delete(moment)", ".yapDeleteFailure($deleteFailed) { visual.delete(moment) }", "guard visual.delete(moment) else {"]
                        .contains(line.trimmingCharacters(in: .whitespaces)), "\(path): \(line)"
                )
            }
            XCTAssertTrue(try code(path).contains(".yapDeleteFailure($deleteFailed)"), path)
        }
        // The viewer and the grid delete with Undo. One that could not begin says so there and then, and
        // one that failed once Undo was over says so in the viewer, with the photo back.
        for (path, call) in [
            ("Yap/Services/YapMediaViewerModel.swift", "guard visual.deleteSoon([moment]) else {"),
            ("Yap/Views/YapMomentGrid.swift", "guard visual.deleteSoon(moments) else {")
        ] {
            let text = try code(path)
            XCTAssertFalse(text.contains("visual.delete("), path)
            XCTAssertEqual(text.components(separatedBy: "deleteSoon(").count - 1, 1, path)
            XCTAssertTrue(try block(text, call).contains("say(\"Couldn't delete. Try again.\")"), path)
        }
        assertInOrder(
            ["visual.$failedDeletions.dropFirst()", "say(\"Couldn't delete. Try again.\")"],
            in: try code("Yap/Services/YapMediaViewerModel.swift")
        )
        let alert = try block(try code("Yap/Views/YapVisualMomentViews.swift"), "func yapDeleteFailure(_ isShown: Binding<Bool>, retry: @escaping () -> Bool) -> some View {")
        assertInOrder(["alert(\"Couldn't delete. Try again.\"", "Button(\"Try Again\"", "if !retry() { isShown.wrappedValue = true }"], in: alert)
    }

    func testALockThatFailedKeepsThePhotoAndOffersUndoAndAnotherTry() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let lock = try block(service, "func lock(_ moment: YapVisualMoment) -> Bool {")
        XCTAssertEqual(lock.components(separatedBy: "return false").count, lock.components(separatedBy: "lockFailed(current").count, "every way it can fail")
        XCTAssertTrue(try block(service, "private func lockFailed(_ moment: YapVisualMoment, wasBeingCopied: Bool) {").contains("hold.keep(moment.id, because: .lockFailed)"))
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let failed = try block(try block(camera, "private func lock(_ moment: YapVisualMoment) {"), "guard visual.lock(moment) else {")
        for lets in ["dropNotice", "releaseCapture", "notice = nil", "dismissNotice"] {
            XCTAssertFalse(failed.contains(lets), lets)
        }
        let pill = try block(camera, "private struct YapCaptureUndoPill: View {")
        XCTAssertTrue(pill.contains("key(\"Retry\", filled: false)"))
        XCTAssertTrue(pill.contains("key(\"Undo\", filled: true)"))
    }

    func testALockedMomentIsDrawnWithoutItsPhotoFromTheFirstFrameOn() throws {
        let page = try code("Yap/Views/YapVisualMomentViews.swift")
        let thumbnail = try block(page, "struct YapVisualThumbnail: View {")
        assertInOrder(["if moment.isLocked {", "YapLockedMomentFace(", "} else {", "picture.shows(moment)", "Image(uiImage: picture.image)"], in: thumbnail)
        let shows = try block(page, "func shows(_ moment: YapVisualMoment) -> Bool {")
        XCTAssertTrue(shows.contains("!moment.isLocked && filename == moment.imageFilename"))
        let face = try block(page, "struct YapLockedMomentFace: View {")
        XCTAssertFalse(face.contains("uiImage"))
        XCTAssertFalse(face.contains("blur"))
        // The viewer's page: its picture is gone before the lock is drawn, and neither fades.
        let pager = try code("Yap/Views/YapMediaPager.swift")
        let refresh = try block(pager, "        guard isViewLoaded, let moment = model.moment(id) else { return }\n        guard model.isOpen(id) else {")
        assertInOrder(["letGo()", "showLock(moment)", "return"], in: refresh)
        for part in [thumbnail, refresh, try block(pager, "private func showLock(_ moment: YapVisualMoment) {")] {
            XCTAssertFalse(part.contains(".opacity)"), "nothing fades")
            XCTAssertFalse(part.contains("withAnimation"))
            XCTAssertFalse(part.contains("UIView.animate"))
        }
        // The one the Ambient deck and the live meeting use.
        let deck = try block(try code("Yap/Views/YapDeckMedia.swift"), "struct YapDeckVisualThumb: View {")
        assertInOrder(["if moment.isLocked {", "YapLockedMomentFace(", "} else {", "picture.shows(moment)", "Image(uiImage: picture.image)", "YapDecodedPicture.load(for: moment"], in: deck)
        XCTAssertEqual(deck.components(separatedBy: "uiImage").count - 1, 1)
        for fades in [".opacity)", "withAnimation", "memoryImage("] { XCTAssertFalse(deck.contains(fades), fades) }
        let last = try block(try code("Yap/Views/YapCameraLastCapture.swift"), "struct YapCameraLastCapture<Shape: InsettableShape>: View {")
        assertInOrder(["if last.isLocked {", "YapLockedMomentFace(", "} else {", "YapDeckVisualThumb(", ".id(last.imageFilename)"], in: last)
    }

    func testTheEditorAsksForItsGrantAgainOnceThePhotoIsDecoded() throws {
        let start = try block(try code("Yap/Services/YapMediaViewerModel.swift"), "func startRedacting(_ moment: YapVisualMoment) {")
        assertInOrder(["visual.openLocked(", "YapVisualImageProcessor.decode(data)", "visual.access.allowsOriginal(of: current)", "redacting = picture"], in: start)
        XCTAssertEqual(start.components(separatedBy: "redacting = picture").count - 1, 1)
    }

    func testLockingLetsGoOfEverythingAtOnceAndTakesItBackFromTheMac() throws {
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        assertInOrder([
            "YapMomentAuthenticator.isAvailable", "store.lockVisualMoment(", "macs: mediaSync.macs(thatMayHave: current)", "access.close(",
            "cancelPhotoSave(", "dropHold(", "images.forget(filename: current.imageFilename)", "mediaSync.takeBack(", "reload()",
        ], in: try block(service, "func lock(_ moment: YapVisualMoment) -> Bool {"))
        assertInOrder(["callBack(id)", "takeBackPending()"], in: try block(try code("Yap/Services/YapVisualMediaSync.swift"), "func takeBack(_ id: UUID) {"))
        XCTAssertTrue(try block(service, "func openLocked(_ moment: YapVisualMoment, reason: String = \"Open this locked moment.\") async -> Bool {")
            .contains("guard await YapMomentAuthenticator.authenticate(reason) else { return false }"))
        XCTAssertEqual(service.components(separatedBy: "access.grant(").count - 1, 1, "Face ID is the only way in")
        // Off the screen, and under Privacy Lock, none stays open.
        assertInOrder(["UIApplication.didEnterBackgroundNotification", "self.closeLockedMoments()"], in: service)

        let model = try code("Yap/Services/YapMediaViewerModel.swift")
        let evict = try block(model, "private func evict() {")
        for part in ["settling?.cancel()", "clip.evict()", "letGoOfWords()"] { XCTAssertTrue(evict.contains(part), part) }
        let clip = try block(try code("Yap/Services/YapClipPlayback.swift"), "func evict() {")
        for part in ["player.pause()", "player.replaceCurrentItem(with: nil)", "staged?.remove()"] { XCTAssertTrue(clip.contains(part), part) }
        let words = try block(model, "private func letGoOfWords() {")
        for part in ["words = YapSealedWords()", "transcript = nil", "lines = []", "redacting = nil"] { XCTAssertTrue(words.contains(part), part) }
        assertInOrder(
            ["access = next", "if !isOpen { evict() }", "host?.pagesChanged()"],
            in: try block(model, "private func accessChanged(_ next: YapMomentAccess) {")
        )
        let picture = try block(try code("Yap/Views/YapMediaPager.swift"), "    func letGo() {\n        loading?.cancel()")
        for part in ["original = nil", "canvas.letGo()"] { XCTAssertTrue(picture.contains(part), part) }
        let locked = try block(try code("Yap/Views/YapMomentViewer.swift"), "struct YapLockedMomentView: View {")
        XCTAssertFalse(locked.contains("blur"))
        XCTAssertFalse(locked.contains("Image(uiImage"))
        for path in [
            "Yap/Views/YapMomentViewer.swift", "Yap/Views/YapVisualMomentViews.swift", "Yap/Services/YapMomentAuthenticator.swift",
            "Yap/Views/YapMediaViewerController.swift", "Yap/Views/YapMediaPager.swift", "Yap/Views/YapMediaViewerChrome.swift",
            "Yap/Views/YapMomentInspector.swift", "Yap/Views/YapMomentGrid.swift", "Yap/Services/YapMediaViewerModel.swift"
        ] {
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
        assertInOrder(["YapPageVision.paint(", "YapRedactionText.visible(", "store.redactVisualMoment(", "macs: mediaSync.macs(thatMayHave: current)", "mediaSync.takeBack("], in: redact)
        XCTAssertTrue(try code("Yap/Views/YapMediaPager.swift").contains("original != nil && model.redacting == nil"))
    }

    func testNothingClaimsToTypeIntoAnotherApp() throws {
        for path in [
            "Yap/Views/YapScanSurfaceView.swift", "Yap/Views/YapVisualMomentViews.swift", "Yap/Views/YapMomentViewer.swift",
            "Yap/Views/YapMediaViewerChrome.swift", "Yap/Views/YapMomentInspector.swift", "Yap/Services/YapMediaViewerModel.swift"
        ] {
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
        for file in ["YapPageVision", "YapMomentAuthenticator", "YapMomentViewer", "YapScanSurfaceView", "YapScanTextIntent",
                     "YapMediaViewerController", "YapMediaPager", "YapMediaViewerChrome", "YapMomentInspector", "YapMomentGrid",
                     "YapMediaViewerModel", "YapClipPlayback"] {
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
