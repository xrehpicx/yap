import AppKit
import AVFoundation
import Combine
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@testable import yap_helper

/// The media viewer: the order of the day's strip, its keys, the full size and when it is let go
/// of, what was said around a photo, when words may be inserted, and redacting and locking one
/// photo or clip on disk. Every folder is the test's own, and no lock here asks for Touch ID.
final class MediaViewerTests: XCTestCase {
    private var tmp: URL!
    private var media: URL { tmp.appendingPathComponent("SyncedMedia", isDirectory: true) }
    private var files: URL { tmp.appendingPathComponent("attachments", isDirectory: true) }
    private var meetings: URL { tmp.appendingPathComponent("Meetings", isDirectory: true) }
    /// 2027-01-15 08:00 UTC.
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let day = "2027-01-15"

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-media-viewer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    // MARK: - Fixtures

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Left half red, right half blue: what is under a rectangle is never black by itself.
    private func picture(width: Int = 200, height: Int = 100) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// RGB at a pixel counted from the top left corner.
    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel.prefix(3).map(Int.init)
    }

    private func photo(
        _ id: String, at date: Date, session: String? = nil, meeting: String? = nil, caption: String? = nil, ocr: String? = nil
    ) -> AmbientSyncedPhoto {
        AmbientSyncedPhoto(
            id: id, momentId: nil, capturedAt: date, receivedAt: date, kind: .whiteboard, dateKey: day, caption: caption,
            ocrText: ocr, attachedTo: "ambient", sessionId: session, imageURL: tmp.appendingPathComponent("\(id).jpg"),
            bytes: 10, meetingId: meeting)
    }

    private func clip(_ id: String, at date: Date, meeting: String? = nil, seconds: Double? = nil) -> AmbientLocalAttachment {
        AmbientLocalAttachment(
            id: id, source: .cameraVideo, media: .movie, displayName: "Camera clip", fileExtension: "mov", bytes: 10,
            capturedAt: date, sessionId: nil, meetingId: meeting, timestampSeconds: seconds,
            fileURL: tmp.appendingPathComponent("\(id).mov"))
    }

    private func document(
        _ id: String, start: Date, ambient: Bool = false, _ lines: [(Double, Double, String)]
    ) -> MeetingTranscriptDocument {
        var doc = MeetingTranscriptDocument(
            id: id, title: "Session", createdAt: iso(start), endedAt: iso(start.addingTimeInterval(600)), status: .completed,
            captureMode: .singleMic, speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja")],
            segments: lines.enumerated().map { index, line in
                MeetingSegment(
                    id: "\(id)-\(index)", speakerId: "S0", speakerLabel: "S0", start: line.0, end: line.1, text: line.2,
                    channel: .mic)
            },
            metrics: MeetingQualityMetadata(durationSeconds: 600), isAmbient: ambient)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        return doc
    }

    private func record(_ doc: MeetingTranscriptDocument, encrypted: Bool = false) -> MeetingSessionRecord {
        var record = MeetingStore.summaryRecord(for: doc, directoryPath: meetings.appendingPathComponent(doc.id).path)
        record.isEncrypted = encrypted
        return record
    }

    /// A photo and its sidecar as the endpoint leaves them.
    private func writePhoto(
        id: String = UUID().uuidString, momentId: String? = nil, caption: String? = "Budget", ocr: String? = nil,
        receivedAt: Date? = nil
    ) throws -> MediaViewerItem {
        let directory = media.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(), as: .jpeg, quality: 1))
        XCTAssertTrue(PhoneSyncMediaFiles.write(bytes, to: directory.appendingPathComponent("\(id).jpg")))
        let record = PhoneSyncMediaRecord(
            id: id, momentId: momentId, capturedAt: iso(t0), receivedAt: iso(receivedAt ?? t0), kind: "whiteboard",
            dateKey: day, caption: caption, ocrText: ocr, attachedTo: "ambient", sessionId: nil, useAsDayCover: false,
            mimeType: "image/jpeg", fileName: "\(id).jpg", bytes: bytes.count, deviceId: "IPHONE-1", dayCoverFileName: nil)
        XCTAssertTrue(PhoneSyncMediaFiles.write(
            try XCTUnwrap(PhoneSyncMediaFiles.encoded(record)), to: directory.appendingPathComponent("\(id).json")))
        return MediaViewerItem(try XCTUnwrap(AmbientTimelineStore.syncedPhoto(record, in: directory)))
    }

    /// `item` as the lists would read it from disk now.
    private func reread(_ item: MediaViewerItem) throws -> AmbientSyncedPhoto {
        let files = MediaMomentFiles(item)
        let record = try XCTUnwrap(PhoneSyncMediaFiles.record(inSidecar: "\(files.id).json", of: files.directory))
        return try XCTUnwrap(AmbientTimelineStore.syncedPhoto(record, in: files.directory))
    }

    private func attachment(_ id: String) throws -> MediaViewerItem {
        let loaded = AmbientLocalAttachmentStore.load(root: files, meetingsRoot: meetings, privacy: .open).visible
        return try XCTUnwrap(loaded.first { $0.id == id }.flatMap { MediaViewerItem($0) })
    }

    private func words(_ list: [(String, CGRect)]) -> [MediaRecognizedWord] {
        list.enumerated().map { MediaRecognizedWord(text: $1.0, box: $1.1, line: $0 / 2) }
    }

    private func environment(
        _ words: [MediaRecognizedWord]? = [], backend: AmbientVaultKeyBackend = SoftwareVaultBackend()
    ) -> MediaMomentEnvironment {
        MediaMomentEnvironment(
            backend: backend, homeCovers: tmp.appendingPathComponent("covers", isDirectory: true), words: { _ in words })
    }

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    // MARK: - The day's strip

    func testTheStripHoldsOneDayInCaptureOrder() throws {
        let early = MediaViewerItem(photo("A", at: t0))
        let late = MediaViewerItem(photo("B", at: t0.addingTimeInterval(3_600)))
        let film = try XCTUnwrap(MediaViewerItem(clip("C", at: t0.addingTimeInterval(60))))
        let yesterday = MediaViewerItem(photo("D", at: t0.addingTimeInterval(-86_400)))
        var strip = MediaFilmstrip(opening: film, among: [late, yesterday, film, early, late], calendar: calendar)
        XCTAssertEqual(strip.items.map(\.id), ["p-A", "a-C", "p-B"], "one day, oldest first, each once")
        XCTAssertEqual(strip.current?.id, "a-C")

        XCTAssertTrue(strip.step(by: 1))
        XCTAssertEqual(strip.current?.id, "p-B")
        XCTAssertFalse(strip.step(by: 1), "the strip ends; it does not wrap round")
        XCTAssertFalse(strip.canStepForward)
        XCTAssertTrue(strip.step(by: -1))
        XCTAssertTrue(strip.step(by: -1))
        XCTAssertFalse(strip.step(by: -1))
        XCTAssertFalse(strip.canStepBack)
        XCTAssertTrue(strip.select("p-B"))
        XCTAssertFalse(strip.select("p-D"), "another day's is not in it")
    }

    func testTwoTakenAtOnceKeepOneOrderAndOtherFilesStayOut() {
        let a = MediaViewerItem(photo("A", at: t0)), b = MediaViewerItem(photo("B", at: t0))
        XCTAssertEqual(MediaFilmstrip.ordered([b, a]).map(\.id), ["p-A", "p-B"])
        XCTAssertEqual(MediaFilmstrip.ordered([a, b]).map(\.id), ["p-A", "p-B"])
        let pdf = AmbientLocalAttachment(
            id: "P", source: .droppedFile, media: .pdf, displayName: "a.pdf", fileExtension: "pdf", bytes: 1, capturedAt: t0,
            sessionId: nil, meetingId: nil, timestampSeconds: nil, fileURL: tmp)
        XCTAssertNil(MediaViewerItem(pdf), "a PDF is Quick Look's")
    }

    func testTheOpenOneClosesWhenItMayNotBeShownAndFollowsItsReplacement() throws {
        let a = MediaViewerItem(photo("A", at: t0)), b = MediaViewerItem(photo("B", at: t0.addingTimeInterval(5)))
        var strip = MediaFilmstrip(opening: a, among: [a, b], calendar: calendar)
        XCTAssertEqual(strip.reconcile(with: [a, b], calendar: calendar), .unchanged)
        let c = MediaViewerItem(photo("C", at: t0.addingTimeInterval(9)))
        XCTAssertEqual(strip.reconcile(with: [a, b, c], calendar: calendar), .unchanged)
        XCTAssertEqual(strip.items.count, 3, "one that arrives joins the strip")

        var changed = photo("A", at: t0)
        changed = AmbientSyncedPhoto(
            id: changed.id, momentId: nil, capturedAt: changed.capturedAt, receivedAt: changed.receivedAt, kind: changed.kind,
            dateKey: changed.dateKey, caption: nil, ocrText: nil, attachedTo: "ambient", sessionId: nil,
            imageURL: changed.imageURL, bytes: 99)
        XCTAssertEqual(strip.reconcile(with: [MediaViewerItem(changed), b], calendar: calendar), .reload)

        // Replaced under a new name: nothing else is opened while that is on its way.
        XCTAssertEqual(strip.reconcile(with: [b], successor: "p-C", calendar: calendar), .unchanged)
        XCTAssertEqual(strip.reconcile(with: [b, c], successor: "p-C", calendar: calendar), .reload)
        XCTAssertEqual(strip.current?.id, "p-C")
        XCTAssertEqual(strip.reconcile(with: [b], calendar: calendar), .gone)
        XCTAssertFalse(strip.items.contains { $0.id == "p-C" })
    }

    func testKeys() {
        func command(_ code: UInt16, _ text: String = "", _ modifiers: MediaViewerCommand.Modifiers = [], redacting: Bool = false)
            -> MediaViewerCommand?
        { MediaViewerCommand.command(keyCode: code, characters: text, modifiers: modifiers, redacting: redacting) }
        XCTAssertEqual(command(49), .close)
        XCTAssertEqual(command(53), .close)
        XCTAssertEqual(command(123), .previous)
        XCTAssertEqual(command(124), .next)
        XCTAssertEqual(command(36), .insert)
        XCTAssertEqual(command(8, "c", .command), .copy)
        XCTAssertEqual(command(24, "=", .command), .zoomIn)
        XCTAssertEqual(command(24, "+", [.command, .shift]), .zoomIn)
        XCTAssertEqual(command(27, "-", .command), .zoomOut)
        XCTAssertEqual(command(29, "0", .command), .actualFit)
        XCTAssertNil(command(8, "c", [.command, .option]))
        XCTAssertNil(command(0, "a"))
        // Redacting, Escape leaves that and not the viewer, and nothing moves on by accident.
        XCTAssertEqual(command(53, redacting: true), .leaveRedaction)
        XCTAssertNil(command(49, redacting: true))
        XCTAssertNil(command(124, redacting: true))
        XCTAssertNil(command(36, redacting: true))
        XCTAssertEqual(command(51, redacting: true), .deleteRedaction)
        XCTAssertEqual(command(6, "z", .command, redacting: true), .undoRedaction)
        XCTAssertNil(command(6, "z", .command))
    }

    @MainActor
    func testThePanelOffersEveryKeyToTheViewerFirst() throws {
        let panel = MediaViewerPanel()
        defer { panel.onKey = nil }
        XCTAssertTrue(panel.styleMask.contains([.resizable, .nonactivatingPanel]))
        XCTAssertTrue(panel.canBecomeKey)
        var seen: [UInt16] = []
        panel.onKey = { event in
            seen.append(event.keyCode)
            return true
        }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        panel.sendEvent(try key(49, " "))
        XCTAssertTrue(panel.performKeyEquivalent(with: try key(8, "c", .command)))
        XCTAssertEqual(seen, [49, 8])
    }

    // MARK: - The full size

    private actor Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func wait() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    @MainActor
    func testTheFullSizeIsLetGoOfAtOnceAndALateDecodeIsThrownAway() async throws {
        let full = MediaFullResolution()
        let image = try picture()
        var ready = 0
        let arrived = expectation(description: "ready")
        full.onReady = { _ in
            ready += 1
            arrived.fulfill()
        }
        XCTAssertNil(full.image, "nothing is decoded until it is asked for")
        full.request("p-A") { pixels in
            XCTAssertEqual(pixels, MediaImages.fullPixels)
            return image
        }
        await fulfillment(of: [arrived], timeout: 10)
        XCTAssertNotNil(full.image)
        full.request("p-A") { _ in
            XCTFail("it is here already")
            return nil
        }
        full.evict()
        XCTAssertNil(full.image)
        XCTAssertNil(full.itemID)

        // Moved on while it was being decoded.
        let gate = Gate()
        let finished = expectation(description: "decoded")
        full.request("p-B") { _ in
            await gate.wait()
            finished.fulfill()
            return image
        }
        full.evict()
        await gate.open()
        await fulfillment(of: [finished], timeout: 10)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(full.image)
        XCTAssertEqual(ready, 1)
    }

    @MainActor
    func testMovingOnAndClosingLetGoOfEverythingDecoded() async throws {
        let first = try writePhoto(), second = try writePhoto()
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.environment = environment()
        model.open(first, among: [first, second])
        try await until("the picture shows") { model.phase == .ready }
        model.canvas(didZoomTo: 1)
        XCTAssertNil(model.fullResolution.itemID, "a picture that fits needs no full size")
        model.canvas(didZoomTo: 2.5)
        try await until("the full size is here") { model.fullResolution.image != nil }
        let opened = model.item?.id
        model.step(by: model.strip.canStepForward ? 1 : -1)
        XCTAssertNotEqual(model.item?.id, opened)
        XCTAssertNil(model.fullResolution.image, "gone with the picture it was of")
        XCTAssertNil(model.image)
        try await until("the next shows") { model.phase == .ready }
        model.canvas(didZoomTo: 3)
        try await until("its full size is here") { model.fullResolution.image != nil }
        model.close()
        XCTAssertNil(model.fullResolution.image)
        XCTAssertNil(model.image)
        XCTAssertNil(model.item)
    }

    func testDecodingIsBoundedAndNeverLargerThanThePicture() throws {
        let data = try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(width: 900, height: 300), as: .png))
        XCTAssertEqual(MediaImages.decode(data, maxPixels: 300)?.width, 300)
        XCTAssertEqual(MediaImages.decode(data, maxPixels: MediaImages.fullPixels)?.width, 900)
        XCTAssertNil(MediaImages.decode(Data("not a picture".utf8), maxPixels: 100))
    }

    // MARK: - Where the picture is

    func testThePictureIsPlacedExactlyAtAnyWindowSize() {
        let wide = CGSize(width: 1600, height: 800)
        XCTAssertEqual(
            MediaCanvasGeometry.fitted(wide, in: CGRect(x: 0, y: 0, width: 800, height: 800)),
            CGRect(x: 0, y: 200, width: 800, height: 400))
        XCTAssertEqual(
            MediaCanvasGeometry.contentsRect(wide, in: CGRect(x: 0, y: 0, width: 800, height: 800)),
            CGRect(x: 0, y: 0.25, width: 1, height: 0.5))
        XCTAssertEqual(
            MediaCanvasGeometry.contentsRect(wide, in: CGRect(x: 0, y: 0, width: 400, height: 200)),
            MediaRedactionGeometry.unit, "a view of the picture's own shape is all picture")
        XCTAssertEqual(MediaCanvasGeometry.contentsRect(.zero, in: .zero), MediaRedactionGeometry.unit)
    }

    func testADoubleClickZoomsToTextOrTwoAndAHalfTimesAndBackOut() {
        let lines = [
            CGRect(x: 0.1, y: 0.10, width: 0.3, height: 0.04), CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.04),
            CGRect(x: 0.7, y: 0.80, width: 0.2, height: 0.04),
        ]
        let empty = MediaCanvasGeometry.smartZoom(at: CGPoint(x: 0.5, y: 0.5), zoom: 1, text: lines)
        XCTAssertEqual(empty, .init(zoom: 2.5, center: CGPoint(x: 0.5, y: 0.5)))
        let block = MediaCanvasGeometry.smartZoom(at: CGPoint(x: 0.2, y: 0.12), zoom: 1, text: lines)
        XCTAssertEqual(block.center.x, 0.25, accuracy: 0.001, "the two lines that run on, not the one far away")
        XCTAssertEqual(block.center.y, 0.145, accuracy: 0.001)
        XCTAssertEqual(block.zoom, 3, accuracy: 0.001)
        XCTAssertEqual(MediaCanvasGeometry.smartZoom(at: CGPoint(x: 0.2, y: 0.12), zoom: 2, text: lines).zoom, 1)
    }

    @MainActor
    func testTheCanvasKeepsThePictureAndItsTextTogetherThroughResizeAndZoom() throws {
        let canvas = MediaCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        canvas.show(MediaImages.nsImage(try picture(width: 400, height: 100)))
        canvas.layoutSubtreeIfNeeded()
        XCTAssertEqual(canvas.imageView.frame.size, CGSize(width: 800, height: 200))
        canvas.setFrameSize(NSSize(width: 400, height: 600))
        canvas.layoutSubtreeIfNeeded()
        XCTAssertEqual(canvas.imageView.frame.size, CGSize(width: 400, height: 100))
        XCTAssertEqual(canvas.overlay.frame, canvas.imageView.frame)
        XCTAssertIdentical(canvas.overlay.trackingImageView, canvas.imageView)
        canvas.setZoom(2.5)
        XCTAssertEqual(canvas.zoom, 2.5, accuracy: 0.01)
        XCTAssertEqual(canvas.contentsRect(for: canvas.overlay), MediaRedactionGeometry.unit)
        // The sharp copy of the same picture takes its place without moving it.
        canvas.show(MediaImages.nsImage(try picture(width: 4000, height: 1000)))
        XCTAssertEqual(canvas.zoom, 2.5, accuracy: 0.01)
        canvas.show(MediaImages.nsImage(try picture(width: 300, height: 300)))
        XCTAssertEqual(canvas.zoom, 1, accuracy: 0.01, "another picture starts whole")
        canvas.show(nil, redacting: true)
        XCTAssertTrue(canvas.overlay.isHidden, "no selecting text while redacting")
        XCTAssertEqual(canvas.overlay.preferredInteractionTypes, [])
        canvas.tearDown()
        XCTAssertNil(canvas.imageView.image)
    }

    // MARK: - Redaction: where

    func testRectanglesAreKeptAsPartsOfThePictureAndRoundOutwards() {
        let size = CGSize(width: 400, height: 200)
        XCTAssertEqual(
            MediaRedactionGeometry.normalized(CGRect(x: 100, y: 50, width: 200, height: 100), in: size),
            CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        XCTAssertEqual(
            MediaRedactionGeometry.normalized(CGRect(x: 300, y: 150, width: -200, height: -100), in: size),
            CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), "drawn from any corner")
        XCTAssertEqual(
            MediaRedactionGeometry.normalized(CGRect(x: -50, y: 150, width: 100, height: 500), in: size),
            CGRect(x: 0, y: 0.75, width: 0.125, height: 0.25), "held inside the picture")
        XCTAssertEqual(
            MediaRedactionGeometry.pixels(CGRect(x: 0.101, y: 0.101, width: 0.1, height: 0.1), width: 100, height: 100),
            CGRect(x: 10, y: 10, width: 11, height: 11), "a pixel partly covered is covered")
        XCTAssertEqual(
            MediaRedactionGeometry.fromVision(CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.1)).minY, 0.2, accuracy: 1e-9)
    }

    func testRectanglesSnapToTextAndFacesNearby() {
        let line = CGRect(x: 0.2, y: 0.40, width: 0.5, height: 0.05)
        let whole = MediaRedactionGeometry.snapped(CGRect(x: 0.205, y: 0.41, width: 0.49, height: 0.03), to: [line])
        XCTAssertEqual(whole.minX, 0.2, accuracy: 1e-9)
        XCTAssertEqual(whole.maxX, 0.7, accuracy: 1e-9)
        XCTAssertEqual(whole.minY, 0.4, accuracy: 1e-9)
        XCTAssertEqual(whole.maxY, 0.45, accuracy: 1e-9)
        // Two words of it: the whole height, and only those two words.
        let part = MediaRedactionGeometry.snapped(CGRect(x: 0.3, y: 0.415, width: 0.1, height: 0.025), to: [line])
        XCTAssertEqual(part.minX, 0.3, accuracy: 1e-9)
        XCTAssertEqual(part.maxX, 0.4, accuracy: 1e-9)
        XCTAssertEqual(part.height, 0.05, accuracy: 1e-9)
        let far = CGRect(x: 0.8, y: 0.8, width: 0.1, height: 0.1)
        let alone = MediaRedactionGeometry.snapped(far, to: [line])
        XCTAssertEqual(alone.minX, far.minX, accuracy: 1e-9)
        XCTAssertEqual(alone.maxY, far.maxY, accuracy: 1e-9)
    }

    func testADraftUndoesDeletesAndIgnoresAClick() {
        var draft = MediaRedactionDraft()
        XCTAssertFalse(draft.add(CGRect(x: 0.5, y: 0.5, width: 0.001, height: 0.001)))
        XCTAssertFalse(draft.hasChanges)
        XCTAssertTrue(draft.add(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)))
        XCTAssertTrue(draft.add(CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)))
        draft.select(at: CGPoint(x: 0.15, y: 0.15))
        XCTAssertEqual(draft.selected, 0)
        XCTAssertTrue(draft.removeSelected())
        XCTAssertEqual(draft.rects.count, 1)
        draft.undo()
        XCTAssertEqual(draft.rects.count, 2)
        draft.undo()
        draft.undo()
        XCTAssertFalse(draft.hasChanges)
    }

    // MARK: - Redaction: pixels and words

    func testCoveredPartsAreSolidAndTheRestIsUntouched() throws {
        let image = try picture()
        let flat = try XCTUnwrap(MediaRedactionRenderer.flatten(image, rects: [CGRect(x: 0.4, y: 0, width: 0.2, height: 0.5)]))
        XCTAssertEqual([flat.width, flat.height], [200, 100])
        for x in stride(from: 80, through: 119, by: 3) {
            for y in stride(from: 0, through: 49, by: 7) { XCTAssertEqual(try rgb(flat, x, y), [0, 0, 0], "\(x),\(y)") }
        }
        XCTAssertEqual(try rgb(flat, 79, 10), try rgb(image, 79, 10))
        XCTAssertEqual(try rgb(flat, 120, 10), try rgb(image, 120, 10))
        XCTAssertEqual(try rgb(flat, 100, 50), try rgb(image, 100, 50), "the lower half is not covered: top left is the origin")

        // Nothing under the block reaches the copy: two pictures that differ only there come out the same.
        let other = try XCTUnwrap(MediaRedactionRenderer.flatten(
            try XCTUnwrap(MediaRedactionRenderer.flatten(image, rects: [CGRect(x: 0.45, y: 0.1, width: 0.05, height: 0.1)])),
            rects: [CGRect(x: 0.4, y: 0, width: 0.2, height: 0.5)]))
        XCTAssertEqual(flat.dataProvider?.data as Data?, other.dataProvider?.data as Data?)
    }

    func testCoveredWordsLeaveWhatIsStored() {
        let read = words([
            ("Total:", CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.05)), ("$420.50", CGRect(x: 0.3, y: 0.1, width: 0.1, height: 0.05)),
            ("Card", CGRect(x: 0.1, y: 0.3, width: 0.1, height: 0.05)), ("4111-2222", CGRect(x: 0.3, y: 0.3, width: 0.2, height: 0.05)),
        ])
        let rects = [CGRect(x: 0.28, y: 0.28, width: 0.3, height: 0.1)]
        XCTAssertEqual(
            MediaRedactionText.stripped("TOTAL $420.50\nCard 4111-2222\nPaid with 4111-2222.", words: read, rects: rects),
            "TOTAL $420.50\nCard", "gone wherever it stands, and so is a word this Mac did not read")
        XCTAssertEqual(MediaRedactionText.stripped("Card 41l1-2222", words: read, rects: rects), "Card", "misread by the iPhone")
        XCTAssertEqual(MediaRedactionText.stripped("Total: 1", words: read, rects: []), "Total: 1")
        // Fails closed.
        XCTAssertNil(MediaRedactionText.stripped("Card 4111-2222", words: nil, rects: rects))
        XCTAssertNil(MediaRedactionText.stripped("Card 4111-2222", words: [], rects: rects))
        XCTAssertNil(MediaRedactionText.stripped("4111-2222", words: read, rects: rects))
        XCTAssertEqual(MediaRedactionText.text(read), "Total: $420.50\nCard 4111-2222")
    }

    func testAWordOnlyPartlyCoveredCountsAsCovered() {
        let word = MediaRecognizedWord(text: "secret", box: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.1), line: 0)
        XCTAssertTrue(MediaRedactionText.isCovered(word, by: [CGRect(x: 0.35, y: 0.2, width: 0.3, height: 0.1)]))
        XCTAssertFalse(MediaRedactionText.isCovered(word, by: [CGRect(x: 0.399, y: 0.2, width: 0.3, height: 0.1)]))
    }

    // MARK: - Redaction: on disk

    func testRedactingAPhotoChangesEveryCopyAndCanBeTakenBack() throws {
        let item = try writePhoto(ocr: "Pin 9876")
        let kept = MediaMomentFiles(item)
        let original = try Data(contentsOf: kept.media)
        let read = words([
            ("Pin", CGRect(x: 0.05, y: 0.1, width: 0.1, height: 0.1)), ("9876", CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.1)),
        ])
        let rect = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        XCTAssertEqual(try MediaMomentStore.redact(item, rects: [rect], environment: environment(read)), kept.id)

        let now = try reread(item)
        XCTAssertEqual(now.ocrText, "Pin", "search and Copy Text know no more than that")
        XCTAssertFalse(now.matches("9876"))
        XCTAssertEqual(now.caption, "Budget", "the user's own words are left alone")
        XCTAssertEqual(now.bytes, try Data(contentsOf: kept.media).count)
        // The photo's own file is the redacted one: the timeline, Finder and sharing all read that.
        let shown = try XCTUnwrap(MediaImages.decode(try Data(contentsOf: kept.media), maxPixels: 4_000))
        XCTAssertLessThan(try rgb(shown, 150, 20).max() ?? 255, 12)
        XCTAssertGreaterThan(try rgb(shown, 150, 80)[2], 180)
        XCTAssertEqual(try Data(contentsOf: kept.original), original)
        let recipe = try XCTUnwrap(kept.loadRecipe())
        XCTAssertEqual(recipe.rects, [rect])
        XCTAssertFalse(String(decoding: try Data(contentsOf: kept.recipe), as: UTF8.self).contains("9876"))

        // Moved elsewhere: worked out from the original, so what was covered shows again.
        try MediaMomentStore.redact(
            MediaViewerItem(now), rects: [CGRect(x: 0, y: 0, width: 0.3, height: 0.5)], environment: environment(read))
        XCTAssertEqual(try reread(item).ocrText, "9876")
        let moved = try XCTUnwrap(MediaImages.decode(try Data(contentsOf: kept.media), maxPixels: 4_000))
        XCTAssertGreaterThan(try rgb(moved, 150, 20)[2], 180)
        XCTAssertLessThan(try rgb(moved, 20, 20).max() ?? 255, 12)

        try MediaMomentStore.redact(MediaViewerItem(try reread(item)), rects: [], environment: environment(read))
        XCTAssertEqual(try Data(contentsOf: kept.media), original)
        XCTAssertEqual(try reread(item).ocrText, "Pin 9876")
        XCTAssertEqual(names(in: kept.directory), ["\(kept.id).jpg", "\(kept.id).json"])
    }

    func testRedactingAnAttachmentKeepsItUnderANewName() throws {
        let png = try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(), as: .png))
        let first = try AmbientLocalAttachmentStore.ingest(
            data: png, fileExtension: "png", as: .screenGrab, target: .meeting(id: "mtg-1", timestampSeconds: 42),
            capturedAt: t0, displayName: "Screen grab", root: files)
        let item = try XCTUnwrap(MediaViewerItem(first))
        let id = try MediaMomentStore.redact(
            item, rects: [CGRect(x: 0, y: 0, width: 0.5, height: 1)], environment: environment())
        XCTAssertNotEqual(id, first.id, "so nothing that drew the old one goes on drawing it")
        let next = try attachment(id)
        XCTAssertEqual(next.capturedAt, t0)
        XCTAssertEqual(next.meetingId, "mtg-1")
        XCTAssertEqual(next.meetingSeconds, 42)
        XCTAssertFalse(names(in: files).contains { $0.contains(first.id) })
        let shown = try XCTUnwrap(MediaImages.decode(try Data(contentsOf: next.fileURL), maxPixels: 4_000))
        XCTAssertEqual(try rgb(shown, 20, 50), [0, 0, 0])
        XCTAssertEqual(try Data(contentsOf: MediaMomentFiles(next).original), png)

        let back = try MediaMomentStore.redact(next, rects: [], environment: environment())
        XCTAssertEqual(try Data(contentsOf: attachment(back).fileURL), png)
        XCTAssertEqual(names(in: files).count, 2)
        // What is kept beside it goes with it.
        let again = try MediaMomentStore.redact(
            attachment(back), rects: [MediaRedactionGeometry.unit], environment: environment())
        XCTAssertTrue(AmbientLocalAttachmentStore.remove(id: again, root: files))
        XCTAssertEqual(names(in: files), [])
    }

    func testAClipCannotBeRedacted() throws {
        let film = try XCTUnwrap(MediaViewerItem(clip("C", at: t0)))
        XCTAssertThrowsError(try MediaMomentStore.redact(film, rects: [MediaRedactionGeometry.unit])) {
            XCTAssertEqual($0 as? MediaMomentError, .notAPicture)
        }
    }

    // MARK: - Lock

    func testLockingAPhotoLeavesOnlyColoursAndOpensAgainWhole() throws {
        let backend = SoftwareVaultBackend()
        let item = try writePhoto(ocr: "Pin 9876")
        let kept = MediaMomentFiles(item)
        let original = try Data(contentsOf: kept.media)
        let rect = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        let read = words([("Pin", CGRect(x: 0.05, y: 0.1, width: 0.1, height: 0.1))])
        try MediaMomentStore.redact(item, rects: [rect], environment: environment(read, backend: backend))
        let redacted = MediaViewerItem(try reread(item))
        try MediaMomentStore.lock(redacted, environment: environment(backend: backend))

        XCTAssertTrue(kept.isLocked)
        let locked = try reread(item)
        XCTAssertNil(locked.caption)
        XCTAssertNil(locked.ocrText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.original.path), "the original is not left beside it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.recipe.path))
        for name in names(in: kept.directory) {
            let data = try Data(contentsOf: kept.directory.appendingPathComponent(name))
            XCTAssertNil(data.range(of: original.suffix(200)), "\(name) holds some of the original")
            XCTAssertNil(data.range(of: Data("Budget".utf8)), "\(name) holds the caption")
        }
        // A drawing, not a blurred photo: as large as every other placeholder.
        let drawn = try XCTUnwrap(MediaImages.decode(try Data(contentsOf: kept.media), maxPixels: 4_000))
        XCTAssertEqual(max(drawn.width, drawn.height), Int(MediaLockPlaceholder.longestSide))

        XCTAssertThrowsError(try MediaMomentStore.redact(MediaViewerItem(locked), rects: [rect], environment: environment()))
        XCTAssertThrowsError(
            try MediaMomentStore.unlock(MediaViewerItem(locked), reason: "", environment: environment()), "another Mac's key")

        let open = try MediaMomentStore.unlock(MediaViewerItem(locked), reason: "", environment: environment(backend: backend))
        XCTAssertEqual(open.data, original)
        XCTAssertEqual(open.details.caption, "Budget")
        let shown = try XCTUnwrap(open.picture(maxPixels: 4_000))
        XCTAssertEqual(try rgb(shown, 150, 20), [0, 0, 0], "still redacted while it is unlocked")
        XCTAssertTrue(kept.isLocked, "looking at it does not take the lock off")

        try MediaMomentStore.removeLock(MediaViewerItem(locked), unlocked: open)
        XCTAssertFalse(kept.isLocked)
        let back = try reread(item)
        XCTAssertEqual(back.caption, "Budget")
        XCTAssertEqual(back.ocrText, "Pin")
        XCTAssertEqual(kept.loadRecipe()?.rects, [rect])
        XCTAssertEqual(try Data(contentsOf: kept.original), original)
        XCTAssertFalse(names(in: kept.directory).contains { $0.hasSuffix(".yapenc") || $0.hasSuffix(".vault.json") })
    }

    func testLockingAClipHidesItsNameAndItsFile() throws {
        let backend = SoftwareVaultBackend()
        let bytes = Data((0..<5_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let first = try AmbientLocalAttachmentStore.ingest(
            data: bytes, fileExtension: "mov", as: .cameraVideo, target: .ambient(sessionId: nil), capturedAt: t0,
            displayName: "Garden", root: files)
        let id = try MediaMomentStore.lock(try XCTUnwrap(MediaViewerItem(first)), environment: environment(backend: backend))
        let locked = try attachment(id)
        XCTAssertFalse(locked.isClip, "its own file is a drawing now")
        XCTAssertFalse(names(in: files).contains { $0.hasSuffix(".mov") })
        XCTAssertNotNil(MediaImages.decode(try Data(contentsOf: locked.fileURL), maxPixels: 100))
        if case .attachment(let shown) = locked.content { XCTAssertEqual(shown.displayName, "Locked clip") }
        let open = try MediaMomentStore.unlock(locked, reason: "", environment: environment(backend: backend))
        XCTAssertTrue(open.details.isClip)
        XCTAssertNil(open.picture(maxPixels: 100))
        let back = try attachment(try MediaMomentStore.removeLock(locked, unlocked: open))
        XCTAssertTrue(back.isClip)
        XCTAssertEqual(try Data(contentsOf: back.fileURL), bytes)
        if case .attachment(let shown) = back.content { XCTAssertEqual(shown.displayName, "Garden") }
    }

    private final class NoKeyBackend: AmbientVaultKeyBackend, @unchecked Sendable {
        var isHardwareBacked: Bool { false }
        var isAvailable: Bool { true }
        func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
            throw AmbientVaultError.keyStorageFailed("test")
        }
        func unwrapDEK(envelope: AmbientVaultEnvelope, reason: String, allowAuthReuseSeconds: TimeInterval) throws -> SymmetricKey {
            throw AmbientVaultError.authenticationCanceled
        }
    }

    func testALockThatFailsChangesNothing() throws {
        let item = try writePhoto(ocr: "Pin")
        let kept = MediaMomentFiles(item)
        let before = try names(in: kept.directory).map { try Data(contentsOf: kept.directory.appendingPathComponent($0)) }
        XCTAssertThrowsError(try MediaMomentStore.lock(item, environment: environment(backend: NoKeyBackend())))
        XCTAssertEqual(names(in: kept.directory), ["\(kept.id).jpg", "\(kept.id).json"])
        XCTAssertEqual(try names(in: kept.directory).map { try Data(contentsOf: kept.directory.appendingPathComponent($0)) }, before)

        let first = try AmbientLocalAttachmentStore.ingest(
            data: try XCTUnwrap(PhoneSyncMediaImage.encoded(picture(), as: .png)), fileExtension: "png", as: .cameraPhoto,
            target: .ambient(sessionId: nil), capturedAt: t0, root: files)
        let listed = names(in: files)
        XCTAssertThrowsError(try MediaMomentStore.lock(
            try XCTUnwrap(MediaViewerItem(first)), environment: environment(backend: NoKeyBackend())))
        XCTAssertEqual(names(in: files), listed)
    }

    @MainActor
    func testLockingInTheViewerLetsGoOfEverythingFirst() async throws {
        let backend = SoftwareVaultBackend()
        let item = try writePhoto()
        let model = MediaViewerModel(store: nil, lockKey: .touchID)
        model.environment = environment(backend: backend)
        model.open(item, among: [item])
        try await until("the picture shows") { model.phase == .ready }
        model.canvas(didZoomTo: 2.5)
        try await until("the full size is here") { model.fullResolution.image != nil }
        let staged = try XCTUnwrap(MediaStaging.stage(try picture(), name: "Photo"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))

        model.lock()
        XCTAssertNil(model.fullResolution.image, "before it is sealed, not after")
        XCTAssertNil(model.image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        try await until("it is locked") { model.phase == .locked }
        model.unlock()
        try await until("it is open again") { model.phase == .ready }
        XCTAssertTrue(model.isUnlockedForNow)
        XCTAssertTrue(MediaMomentFiles(item).isLocked)
        model.lockAgain()
        XCTAssertNil(model.image)
        XCTAssertFalse(model.isUnlockedForNow)
        try await until("it is locked again") { model.phase == .locked }
        model.close()
    }

    func testTheLockIsCalledWhatItIs() {
        XCTAssertEqual(MediaLockCopy.status(.touchID), "Locked with Touch ID")
        XCTAssertEqual(MediaLockCopy.unlockTitle(.touchID), "Unlock with Touch ID")
        for key in [MediaLockCopy.Key.password, .none] {
            XCTAssertFalse((MediaLockCopy.status(key) + MediaLockCopy.lockHelp(key) + MediaLockCopy.unlockTitle(key)).contains("Touch ID"))
        }
    }

    // MARK: - After Forget, and after an edit on the iPhone

    func testWhatIsKeptBesideAForgottenPhotoGoesWithIt() throws {
        let item = try writePhoto()
        let kept = MediaMomentFiles(item)
        try MediaMomentStore.redact(item, rects: [MediaRedactionGeometry.unit], environment: environment())
        XCTAssertFalse(MediaMomentStore.sweepSyncedMedia(root: media, environment: environment()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.original.path), "a photo that is there keeps its original")
        unlink(kept.media.path)
        unlink(kept.sidecar.path)
        _ = MeetingSyncedPhotos.load(root: media, meetingsRoot: meetings, ambientVaultLocked: false, calendar: calendar)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.directory.path), "nor is its empty day left")
    }

    func testANewVersionFromTheIPhoneIsRedactedOrLockedAsTheOldOneWas() throws {
        for locks in [false, true] {
            let moment = UUID().uuidString
            let old = try writePhoto(momentId: moment)
            let env = environment()
            if locks { try MediaMomentStore.lock(old, environment: env) } else {
                try MediaMomentStore.redact(old, rects: [CGRect(x: 0, y: 0, width: 0.5, height: 1)], environment: env)
            }
            // Edited on the iPhone: it arrives whole, and the endpoint removes the old one.
            let new = try writePhoto(momentId: moment, caption: "Edited", receivedAt: t0.addingTimeInterval(60))
            let kept = MediaMomentFiles(old)
            unlink(kept.media.path)
            unlink(kept.sidecar.path)
            XCTAssertTrue(MediaMomentStore.sweepSyncedMedia(root: media, environment: env))
            let next = MediaMomentFiles(new)
            XCTAssertEqual(next.isLocked, locks)
            if !locks {
                let shown = try XCTUnwrap(MediaImages.decode(try Data(contentsOf: next.media), maxPixels: 4_000))
                XCTAssertLessThan(try rgb(shown, 40, 50).max() ?? 255, 12)
            }
            XCTAssertFalse(names(in: kept.directory).contains { $0.contains(kept.id) })
        }
    }

    // MARK: - What was said around it

    func testOnlyWhatWasSaidWithinThirtySecondsShowsAndTheNearestLineIsMarked() {
        let doc = document("m", start: t0, [
            (10, 69, "too early"), (60, 71, "just inside"), (95, 98, "look at this"), (101, 104, "and this"),
            (129, 140, "still inside"), (131, 135, "too late"), (100, 100.5, "   "),
        ])
        let lines = MediaTranscriptWindow.lines(in: doc, around: 100)
        XCTAssertEqual(lines.map(\.text), ["just inside", "look at this", "and this", "still inside"])
        XCTAssertEqual(lines.first?.speaker, "Pooja")
        XCTAssertEqual(MediaTranscriptWindow.closest(in: lines, to: 100), "m-3")
        XCTAssertEqual(MediaTranscriptWindow.closest(in: lines, to: 96), "m-2")
        XCTAssertNil(MediaTranscriptWindow.closest(in: [], to: 0))
        // A clip's words reach thirty seconds past its end.
        XCTAssertTrue(MediaTranscriptWindow.lines(in: doc, around: 100, duration: 5).contains { $0.text == "too late" })
        XCTAssertNil(MediaTranscriptWindow.active(in: lines, at: 99))
        XCTAssertEqual(MediaTranscriptWindow.active(in: lines, at: 102), "m-3")
    }

    func testPhrasesAreMarkedAlongAClip() {
        let doc = document("m", start: t0, [(95, 101, "began before"), (105, 107, "middle"), (112, 115, "after")])
        let marks = MediaTranscriptWindow.markers(
            MediaTranscriptWindow.lines(in: doc, around: 100, duration: 10), clipStart: 100, duration: 10)
        XCTAssertEqual(marks.map(\.id), ["m-0", "m-1"])
        XCTAssertEqual(marks.map(\.fraction), [0, 0.5])
        XCTAssertTrue(MediaTranscriptWindow.markers([], clipStart: 0, duration: 0).isEmpty)
    }

    func testASilentClipBorrowsTheMeetingItWasFilmedInByTheClock() throws {
        let doc = document("mtg", start: t0, [(118, 122, "as you can see here"), (400, 402, "much later")])
        let film = try XCTUnwrap(MediaViewerItem(clip("C", at: t0.addingTimeInterval(120))))
        let sessions = MediaTranscriptWindow.sessions(
            for: film, in: [record(doc)], ambientVaultLocked: false, unlockedSessionId: nil)
        XCTAssertEqual(sessions.map(\.id), ["mtg"])
        let context = try XCTUnwrap(MediaTranscriptWindow.context(for: film, record: record(doc), doc: doc, duration: 4))
        XCTAssertEqual(context.lines.map(\.text), ["as you can see here"])
        XCTAssertEqual(context.captureTime, 120)
        XCTAssertEqual(context.closestID, "mtg-0")
        XCTAssertEqual(context.audioTime(context.lines[0]), 118)
        // Its own place on the meeting's clock counts before the wall's.
        let kept = try XCTUnwrap(MediaViewerItem(clip("K", at: t0, meeting: "MTG", seconds: 401)))
        XCTAssertEqual(
            MediaTranscriptWindow.context(for: kept, record: record(doc), doc: doc)?.lines.map(\.text), ["much later"])
        // Nothing said nearby: no card at all.
        let quiet = try XCTUnwrap(MediaViewerItem(clip("Q", at: t0.addingTimeInterval(260))))
        XCTAssertNil(MediaTranscriptWindow.context(for: quiet, record: record(doc), doc: doc))
    }

    func testAPausedMeetingsClockStandsStill() {
        let pause = MeetingPauseEvent(
            pausedBy: "me", pausedAtSessionSeconds: 60, pausedAt: iso(t0.addingTimeInterval(60)), resumedAtSessionSeconds: 60,
            resumedAt: iso(t0.addingTimeInterval(360)))
        func seconds(_ wall: Double) -> Double {
            MediaTranscriptWindow.sessionSeconds(at: t0.addingTimeInterval(wall), start: t0, pauses: [pause])
        }
        XCTAssertEqual(seconds(30), 30)
        XCTAssertEqual(seconds(200), 60)
        XCTAssertEqual(seconds(380), 80)
        XCTAssertEqual(MediaTranscriptWindow.sessionSeconds(at: t0.addingTimeInterval(-5), start: t0, pauses: []), 0)
    }

    func testALockedMomentSaysNothing() throws {
        let doc = document("amb", start: t0, ambient: true, [(8, 12, "private words")])
        let open = MediaViewerItem(photo("A", at: t0.addingTimeInterval(10), session: "amb"))
        func ids(_ record: MeetingSessionRecord, vault: Bool, unlocked: String?) -> [String] {
            MediaTranscriptWindow.sessions(
                for: open, in: [record], ambientVaultLocked: vault, unlockedSessionId: unlocked).map(\.id)
        }
        XCTAssertEqual(ids(record(doc), vault: false, unlocked: nil), ["amb"])
        XCTAssertEqual(ids(record(doc), vault: true, unlocked: nil), [], "the vault is on")
        XCTAssertEqual(ids(record(doc, encrypted: true), vault: false, unlocked: nil), [])
        XCTAssertEqual(ids(record(doc, encrypted: true), vault: true, unlocked: "amb"), ["amb"])

        // Sealed on disk is never read from there, whatever its record says.
        let directory = meetings.appendingPathComponent("amb", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: directory)
        XCTAssertNotNil(MediaTranscriptWindow.load(for: open, from: [record(doc)]))
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: directory))
        XCTAssertNil(MediaTranscriptWindow.load(for: open, from: [record(doc)]))
        XCTAssertEqual(
            MediaTranscriptWindow.load(for: open, from: [record(doc)], unlocked: doc)?.lines.map(\.text), ["private words"])
    }

    // MARK: - Insert, or Copy

    func testWordsAreInsertedOnlyWhereTheyCertainlyMay() {
        let good = MediaInsertionSignals(
            accessibilityTrusted: true, appName: "Notes", appRunning: true, isPasswordManager: false, elementAlive: true,
            stillFocused: true, isSecure: false, isWritable: true)
        XCTAssertEqual(MediaInsertionVerdict.evaluate(good), .insert(appName: "Notes"))
        XCTAssertEqual(MediaInsertionVerdict.evaluate(good).title(selection: "42"), "Insert in Notes")
        XCTAssertEqual(MediaInsertionVerdict.evaluate(good).title(selection: ""), "Copy", "nothing is selected")
        XCTAssertEqual(MediaInsertionVerdict.copy.title(selection: "42"), "Copy")
        XCTAssertFalse(MediaInsertionVerdict.copy.inserts("42"))

        let faults: [(String, (inout MediaInsertionSignals) -> Void)] = [
            ("no permission", { $0.accessibilityTrusted = false }), ("quit", { $0.appRunning = false }),
            ("no name", { $0.appName = " " }), ("password manager", { $0.isPasswordManager = true }),
            ("window closed", { $0.elementAlive = false }), ("another field", { $0.stillFocused = false }),
            ("password field", { $0.isSecure = true }), ("read only", { $0.isWritable = false }),
        ]
        for (name, fault) in faults {
            var signals = good
            fault(&signals)
            XCTAssertEqual(MediaInsertionVerdict.evaluate(signals), .copy, name)
        }
        XCTAssertEqual(MediaInsertionVerdict.evaluate(MediaInsertionSignals()), .copy, "nothing known")
    }

    // MARK: - Clips

    func testAClipIsReadFromMemoryInParts() {
        XCTAssertEqual(MediaMemoryLoader.range(offset: 0, length: 2, toEnd: false, count: 10), 0..<2)
        XCTAssertEqual(MediaMemoryLoader.range(offset: 8, length: 50, toEnd: false, count: 10), 8..<10)
        XCTAssertEqual(MediaMemoryLoader.range(offset: 4, length: 1, toEnd: true, count: 10), 4..<10)
        XCTAssertNil(MediaMemoryLoader.range(offset: 10, length: 1, toEnd: false, count: 10))
    }

    /// Writes a real, short movie.
    private func movie(seconds: Double = 2) async throws -> URL {
        let url = tmp.appendingPathComponent("clip.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<Int(seconds * 10) {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    @MainActor
    func testAClipOpensFromItsFileAndFromMemoryAndIsLetGoOf() async throws {
        let url = try await movie()
        for playback in [
            MediaClipPlayback(url: url), MediaClipPlayback(data: try Data(contentsOf: url), fileExtension: "mov"),
        ] {
            try await until("its length is known") { playback.duration > 0 || playback.failed }
            XCTAssertFalse(playback.failed)
            XCTAssertEqual(playback.duration, 2, accuracy: 0.2)
            playback.close()
            XCTAssertNil(playback.player)
        }
    }

    @MainActor
    func testAClipInTheViewerShowsTheWordsOfItsMeetingAndGoesToThem() async throws {
        let film = try await movie()
        let doc = document("mtg", start: t0, [(80, 82, "before"), (100.5, 101.5, "during"), (300, 301, "later")])
        let directory = meetings.appendingPathComponent("mtg", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: directory)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(
            sessions: [record(doc)], cues: [], loops: [], snapshot: .init(), timeline: AmbientTimelinePreview(docs: [:]))
        let kept = try AmbientLocalAttachmentStore.ingest(
            fileAt: film, as: .cameraVideo, target: .ambient(sessionId: nil), capturedAt: t0.addingTimeInterval(100), root: files)
        let model = MediaViewerModel(store: store, lockKey: .touchID)
        let item = try XCTUnwrap(MediaViewerItem(kept))
        model.open(item, among: [item])
        try await until("its words show") { model.transcript != nil }
        XCTAssertEqual(model.transcript?.lines.map(\.text), ["before", "during"])
        XCTAssertFalse(model.canRedact)
        let clip = try XCTUnwrap(model.clip)
        model.play(try XCTUnwrap(model.transcript?.lines.last))
        try await until("the clip went there") { clip.time >= 0.45 }
        XCTAssertNil(model.playingLine, "the clip plays, and not the meeting's audio as well")
        model.close()
        XCTAssertNil(clip.player)
        XCTAssertNil(model.transcript)
    }

    // MARK: - Drawn

    @MainActor
    private func until(_ what: String, timeout: TimeInterval = 30, _ done: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !done() {
            if Date() > end { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Lays the viewer out off screen. With `YAP_PREVIEW_DIR` set, it is also written there as a PNG.
    @MainActor
    private func draw(_ model: MediaViewerModel, _ name: String, size: CGSize) throws {
        let host = NSHostingView(rootView: MediaViewerView(model: model).frame(width: size.width, height: size.height))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty else { return }
        let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private func board() throws -> NSImage {
        NSImage(size: NSSize(width: 1200, height: 800), flipped: false) { rect in
            NSColor(white: 0.95, alpha: 1).setFill()
            rect.fill()
            for (row, text) in ["Q3 goals", "Ship the viewer", "Card 4111 2222", "Total $420.50"].enumerated() {
                (text as NSString).draw(at: NSPoint(x: 120, y: 600 - row * 140), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 80, weight: .medium), .foregroundColor: NSColor.black,
                ])
            }
            return true
        }
    }

    @MainActor
    func testTheViewerIsDrawnOpenRedactingAndLocked() async throws {
        let start = Date().addingTimeInterval(-3_600)
        let doc = document("amb", start: start, ambient: true, [
            (5, 9, "Let me put the numbers on the board."), (14, 19, "So this is the total for the quarter, and that is the card we used."),
            (24, 27, "Great, take a photo of it."), (300, 302, "much later"),
        ])
        let directory = meetings.appendingPathComponent("amb", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: directory)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(
            sessions: [record(doc)], cues: [], loops: [], snapshot: .init(), timeline: AmbientTimelinePreview(docs: [:]))
        let picture = try board()
        let items = (0..<6).map {
            MediaViewerItem(photo(
                "P\($0)", at: start.addingTimeInterval(16 + Double($0) * 40), session: "amb", caption: $0 == 0 ? "Quarter numbers" : nil,
                ocr: "Q3 goals\nTotal $420.50"))
        }
        let model = MediaViewerModel(store: store, lockKey: .touchID)
        model.previewImages = Dictionary(uniqueKeysWithValues: items.map { ($0.id, picture) })
        model.railOpen = true
        model.open(items[0], among: items)
        XCTAssertEqual(model.phase, .ready)
        try await until("what was said shows") { model.transcript != nil }
        XCTAssertEqual(model.transcript?.lines.count, 3)
        XCTAssertEqual(model.transcript?.closestID, "amb-1")
        XCTAssertEqual(model.item?.caption, "Quarter numbers")
        try draw(model, "media-viewer-open", size: CGSize(width: 1080, height: 700))
        try draw(model, "media-viewer-small", size: CGSize(width: 760, height: 460))
        model.close()

        // From files of its own: redacting, then locked.
        let png = try XCTUnwrap(PhoneSyncMediaImage.encoded(
            try XCTUnwrap(picture.cgImage(forProposedRect: nil, context: nil, hints: nil)), as: .png))
        let kept = try AmbientLocalAttachmentStore.ingest(
            data: png, fileExtension: "png", as: .cameraPhoto, target: .ambient(sessionId: nil), capturedAt: t0,
            displayName: "Camera snap", root: files)
        let real = MediaViewerModel(store: nil, lockKey: .touchID)
        real.environment = environment(backend: SoftwareVaultBackend())
        real.open(try XCTUnwrap(MediaViewerItem(kept)))
        try await until("the picture shows") { real.phase == .ready }
        XCTAssertNil(real.transcript)
        real.beginRedaction()
        try await until("redacting") { real.draft?.regions.isEmpty == false }
        real.canvas(didDraw: CGRect(x: 0.08, y: 0.42, width: 0.62, height: 0.13))
        XCTAssertEqual(real.draft?.rects.count, 1)
        XCTAssertFalse(real.isBusy, "it can be finished at once")
        try draw(real, "media-viewer-redacting", size: CGSize(width: 900, height: 600))
        // What leaves Yap in the middle of it is solid already.
        let out = await real.exportPicture()
        XCTAssertEqual(try rgb(try XCTUnwrap(out), Int(Double(out!.width) * 0.3), Int(Double(out!.height) * 0.48)), [0, 0, 0])
        real.close()

        let id = try MediaMomentStore.lock(
            try XCTUnwrap(MediaViewerItem(kept)), environment: environment(backend: SoftwareVaultBackend()))
        real.open(try attachment(id))
        try await until("it is locked") { real.phase == .locked }
        XCTAssertFalse(MediaViewerRail.hasContent(real))
        try draw(real, "media-viewer-locked", size: CGSize(width: 900, height: 600))
        real.close()
    }
}
