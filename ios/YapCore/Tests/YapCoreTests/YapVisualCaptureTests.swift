import CoreGraphics
import CoreText
import XCTest
@testable import YapCore
import YapVision

/// Visual capture: photos of whiteboards, slides and moments. How they are kept and thrown
/// away, how their text joins Quick Catch-Up and stays out of it under Privacy Lock, how a
/// photo becomes a day's cover in Vibes, how the text is read off a real image, and how a
/// photo is sent to the Mac.
final class YapVisualCaptureTests: XCTestCase {
    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapVisualCaptureTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.visual.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    /// Whole seconds: the store writes dates as ISO 8601.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func moment(
        _ kind: YapVisualMomentKind = .whiteboard,
        minutesAgo: Double = 1,
        ocr: String? = nil,
        caption: String? = nil,
        cover: Bool = false,
        palette: YapVibesPalette? = nil,
        meeting: UUID? = nil,
        id: UUID = UUID()
    ) -> YapVisualMoment {
        YapVisualMoment(
            id: id,
            capturedAt: now.addingTimeInterval(-minutesAgo * 60),
            kind: kind,
            meetingId: meeting,
            caption: caption,
            ocrText: ocr,
            useAsDayCover: cover,
            dominantPalette: palette,
            calendar: utc
        )
    }

    private func turn(_ text: String, minutesAgo: Double, speaker: String = "Maya", tags: [YapSoundTag] = []) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker,
            text: text,
            timestamp: now.addingTimeInterval(-minutesAgo * 60),
            source: .meeting,
            soundTags: tags
        )
    }

    private let teal = YapVibesPalette(
        dominant: YapVibesRGBColor(r: 0.1, g: 0.6, b: 0.6),
        secondary: YapVibesRGBColor(r: 0.05, g: 0.3, b: 0.35),
        accent: YapVibesRGBColor(r: 0.9, g: 0.8, b: 0.2)
    )

    private func bytes(_ count: Int) -> Data {
        Data(repeating: 0x5A, count: count)
    }

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(colorSpace: srgb, components: [r, g, b, 1])!
    }

    /// A whiteboard: an off-white board with lines of marker on it.
    private func renderWhiteboard(
        _ lines: [(text: String, color: CGColor)],
        width: Int = 1_600,
        height: Int = 1_000,
        fontSize: CGFloat = 76
    ) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: Self.srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(Self.color(0.96, 0.96, 0.94))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        for (index, line) in lines.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): line.color,
            ]
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: attributes))
            context.textPosition = CGPoint(x: 110, y: CGFloat(height) - 170 - CGFloat(index) * fontSize * 1.9)
            CTLineDraw(text, context)
        }
        return context.makeImage()!
    }

    /// A photo that compresses badly: every pixel different from its neighbours.
    private func renderNoise(width: Int, height: Int) -> CGImage {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[index] = UInt8(truncatingIfNeeded: state >> 33)
            pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 41)
            pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 49)
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: Self.srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    // MARK: - The Model

    func testMomentNamesItsPhotoAndItsDay() {
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
        let made = YapVisualMoment(id: id, capturedAt: now, kind: .slide, calendar: utc)
        XCTAssertEqual(made.imageFilename, "0a1b2c3d-0000-4000-8000-00000000abcd.jpg")
        XCTAssertEqual(made.dateKey, YapVibesDates.dayKey(for: now, calendar: utc))
        XCTAssertFalse(made.useAsDayCover)
        XCTAssertNil(made.syncedToMacAt)
        XCTAssertFalse(made.hasText)
    }

    func testOnlyAPhotoNameIsAFilename() {
        XCTAssertTrue(YapVisualMoment.isValidImageFilename(YapVisualMoment.imageFilename(for: UUID())))
        for bad in ["", "photo.jpg", "../x.jpg", "a/b.jpg", "0a1b2c3d-0000-4000-8000-00000000abcd.png",
                    "../../../etc/0a1b2c3d-0000-4000-8000-00000000abcd.jpg", "0a1b2c3d-0000-4000-8000-00000000abcd.jpg/"] {
            XCTAssertFalse(YapVisualMoment.isValidImageFilename(bad), bad)
        }
    }

    func testMomentRoundTripsAndForgivesWhatItDoesNotKnow() throws {
        let original = moment(.whiteboard, ocr: "Ship Friday", caption: "Launch plan", cover: true, palette: teal, meeting: UUID())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(YapVisualMoment.self, from: encoder.encode(original)), original)

        // A kind from a newer build, a file name that is a path, and fields left out.
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","capturedAt":"2027-01-15T08:00:00Z","kind":"hologram","imageFilename":"../../secrets.jpg"}
        """
        let decoded = try decoder.decode(YapVisualMoment.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.kind, .ambientPhoto)
        XCTAssertEqual(decoded.imageFilename, YapVisualMoment.imageFilename(for: id))
        XCTAssertFalse(decoded.useAsDayCover)
        XCTAssertNil(decoded.ocrText)
    }

    func testKindsSayWhatTheyAre() {
        XCTAssertEqual(YapVisualMomentKind.allCases.map(\.displayLabel), ["Whiteboard", "Slide", "Photo", "Cover"])
        XCTAssertTrue(YapVisualMomentKind.whiteboard.readsText)
        XCTAssertTrue(YapVisualMomentKind.ambientPhoto.readsText)
        XCTAssertFalse(YapVisualMomentKind.dayCover.readsText)
        XCTAssertTrue(moment(.slide).showsWriting)
        XCTAssertTrue(moment(.ambientPhoto, ocr: "EXIT").showsWriting)
        XCTAssertFalse(moment(.ambientPhoto).showsWriting)
    }

    // MARK: - Persistence, Deletion and Cleanup

    func testAMomentIsStoredWithItsPhoto() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertEqual(store.loadVisualMoments(), [])

        let saved = moment(.whiteboard, ocr: "Roadmap\nShip Friday", caption: "From standup", palette: teal)
        XCTAssertTrue(store.addVisualMoment(saved, jpegData: bytes(2_048)))

        XCTAssertEqual(store.loadVisualMoments(), [saved])
        let url = try XCTUnwrap(store.visualMomentImageURL(for: saved))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "visual-moments")
        XCTAssertEqual(url.lastPathComponent, "\(saved.id.uuidString.lowercased()).jpg")
        XCTAssertEqual(try Data(contentsOf: url), bytes(2_048))
        XCTAssertEqual(store.visualMomentImageData(for: saved), bytes(2_048))
        XCTAssertEqual(store.visualMomentBytes(), 2_048)

        // A second store on the same container reads the same thing: it is on disk.
        let again = YapSharedStore(customContainerURL: store.containerURL, enableDarwinNotifications: false)
        XCTAssertEqual(again.loadVisualMoments(), [saved])
    }

    func testAChangeMadeByTheOtherProcessIsSeen() {
        let (app, cleanup) = makeStore()
        defer { cleanup() }
        // Yap Keyboard has its own store on the same container.
        let keyboard = YapSharedStore(customContainerURL: app.containerURL, enableDarwinNotifications: false)
        XCTAssertEqual(keyboard.loadVisualMoments(), [])

        let first = moment(.whiteboard, minutesAgo: 3, ocr: "Roadmap")
        app.addVisualMoment(first, jpegData: bytes(16))
        XCTAssertEqual(keyboard.loadVisualMoments(), [first])
        // Asked again with nothing changed: the same answer.
        XCTAssertEqual(keyboard.loadVisualMoments(), [first])

        // The same size on disk, different words: still noticed.
        let changed = app.updateVisualMoment(id: first.id) { $0.ocrText = "Roadmop" }
        XCTAssertEqual(keyboard.loadVisualMoments(), [changed].compactMap { $0 })
        XCTAssertEqual(keyboard.loadVisualMoments().first?.ocrText, "Roadmop")

        app.deleteVisualMoment(id: first.id)
        XCTAssertEqual(keyboard.loadVisualMoments(), [])
        XCTAssertEqual(app.loadVisualMoments(), [])
    }

    func testAMomentWithoutAPhotoIsNotStored() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertFalse(store.addVisualMoment(moment(), jpegData: Data()))
        var escaping = moment()
        escaping.imageFilename = "../outside.jpg"
        XCTAssertFalse(store.addVisualMoment(escaping, jpegData: bytes(10)))
        XCTAssertNil(store.visualMomentImageURL(filename: "../outside.jpg"))
        XCTAssertEqual(store.loadVisualMoments(), [])
    }

    func testMomentsComeBackOldestFirst() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let newest = moment(minutesAgo: 1)
        let oldest = moment(minutesAgo: 30)
        let middle = moment(minutesAgo: 10)
        for item in [newest, oldest, middle] {
            store.addVisualMoment(item, jpegData: bytes(8))
        }
        XCTAssertEqual(store.loadVisualMoments().map(\.id), [oldest.id, middle.id, newest.id])
    }

    func testDeletingAMomentDeletesItsPhoto() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let kept = moment(minutesAgo: 5)
        let gone = moment(minutesAgo: 2)
        store.addVisualMoment(kept, jpegData: bytes(100))
        store.addVisualMoment(gone, jpegData: bytes(300))
        let goneURL = try XCTUnwrap(store.visualMomentImageURL(for: gone))
        XCTAssertTrue(FileManager.default.fileExists(atPath: goneURL.path))

        store.deleteVisualMoment(id: gone.id)

        XCTAssertEqual(store.loadVisualMoments(), [kept])
        XCTAssertFalse(FileManager.default.fileExists(atPath: goneURL.path))
        XCTAssertEqual(store.visualMomentBytes(), 100)
        // Deleting what is not there changes nothing.
        store.deleteVisualMoment(id: UUID())
        XCTAssertEqual(store.loadVisualMoments(), [kept])

        store.clearVisualMoments()
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(store.visualMomentBytes(), 0)
    }

    func testTheOldestPhotosGoFirstWhenThereAreTooMany() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let items = (0..<6).map { moment(minutesAgo: Double(60 - $0 * 10)) } // oldest first
        for item in items {
            store.addVisualMoment(item, jpegData: bytes(1_000))
        }

        let removed = store.pruneVisualMoments(maxCount: 4)

        XCTAssertEqual(Set(removed), Set(items.prefix(2).map(\.id)))
        XCTAssertEqual(store.loadVisualMoments().map(\.id), items.suffix(4).map(\.id))
        for item in items.prefix(2) {
            let url = try XCTUnwrap(store.visualMomentImageURL(for: item))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertEqual(store.visualMomentBytes(), 4_000)
    }

    func testPhotosAreAlsoLimitedByTheRoomTheyTake() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let items = (0..<5).map { moment(minutesAgo: Double(50 - $0 * 10)) }
        for item in items {
            store.addVisualMoment(item, jpegData: bytes(1_000))
        }
        store.pruneVisualMoments(maxBytes: 2_500)
        XCTAssertEqual(store.loadVisualMoments().map(\.id), items.suffix(2).map(\.id))
        XCTAssertLessThanOrEqual(store.visualMomentBytes(), 2_500)
    }

    func testACoverAndTheNewestPhotoOutlastTheCleanup() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let cover = moment(.dayCover, minutesAgo: 600, cover: true)
        let old = moment(minutesAgo: 300)
        let recent = moment(minutesAgo: 20)
        for item in [cover, old, recent] {
            store.addVisualMoment(item, jpegData: bytes(500))
        }
        // The oldest photo of all is the cover, and it stays.
        store.pruneVisualMoments(maxCount: 2)
        XCTAssertEqual(Set(store.loadVisualMoments().map(\.id)), [cover.id, recent.id])

        // Adding one more with no room at all still keeps the one just added.
        let fresh = moment(minutesAgo: 1)
        store.addVisualMoment(fresh, jpegData: bytes(500))
        store.pruneVisualMoments(keeping: fresh.id, maxCount: 1)
        XCTAssertEqual(store.loadVisualMoments().map(\.id), [fresh.id])
    }

    func testAPhotoNoRecordNamesIsCleanedUp() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let kept = moment()
        store.addVisualMoment(kept, jpegData: bytes(64))
        let orphan = store.visualMomentsDirectory.appendingPathComponent(YapVisualMoment.imageFilename(for: UUID()))
        try bytes(64).write(to: orphan)

        XCTAssertEqual(store.pruneVisualMoments(), [])

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(store.loadVisualMoments(), [kept])
        XCTAssertEqual(store.visualMomentBytes(), 64)
    }

    func testADayHasOneCover() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let first = moment(.ambientPhoto, minutesAgo: 30, cover: true)
        store.addVisualMoment(first, jpegData: bytes(8))
        store.markVisualMomentSynced(first, at: now)
        let second = moment(.ambientPhoto, minutesAgo: 5, cover: true)
        store.addVisualMoment(second, jpegData: bytes(8))

        var loaded = Dictionary(uniqueKeysWithValues: store.loadVisualMoments().map { ($0.id, $0) })
        XCTAssertEqual(loaded[first.id]?.useAsDayCover, false)
        XCTAssertEqual(loaded[second.id]?.useAsDayCover, true)
        // The Mac thinks the first is the cover, so it is sent again.
        XCTAssertNil(loaded[first.id]?.syncedToMacAt)

        // Choosing the older one again takes the cover back.
        store.updateVisualMoment(id: first.id) { $0.useAsDayCover = true }
        loaded = Dictionary(uniqueKeysWithValues: store.loadVisualMoments().map { ($0.id, $0) })
        XCTAssertEqual(loaded[first.id]?.useAsDayCover, true)
        XCTAssertEqual(loaded[second.id]?.useAsDayCover, false)

        // A cover on another day is left alone.
        let yesterday = moment(.ambientPhoto, minutesAgo: 60 * 30, cover: true)
        store.addVisualMoment(yesterday, jpegData: bytes(8))
        XCTAssertEqual(store.loadVisualMoments().filter(\.useAsDayCover).count, 2)
    }

    func testAChangedMomentGoesToTheMacAgain() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.slide, ocr: "Q3 targets")
        store.addVisualMoment(item, jpegData: bytes(8))
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])

        store.markVisualMomentSynced(item, at: now)
        XCTAssertEqual(store.loadVisualMoments().first?.syncedToMacAt, now)
        XCTAssertEqual(store.pendingVisualMoments(), [])

        // A caption added afterwards is news to the Mac.
        let captioned = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.caption = "Budget slide" })
        XCTAssertNil(captioned.syncedToMacAt)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])

        // An upload of the version before the caption must not mark the new one as sent.
        store.markVisualMomentSynced(item, at: now)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])
        store.markVisualMomentSynced(captioned, at: now)
        XCTAssertEqual(store.pendingVisualMoments(), [])

        // A change that changes nothing does not send it again.
        store.updateVisualMoment(id: item.id) { $0.caption = "Budget slide" }
        XCTAssertEqual(store.pendingVisualMoments(), [])
        XCTAssertNil(store.updateVisualMoment(id: UUID()) { $0.caption = "nobody" })

        // After unpairing, the next Mac has none of them.
        store.resetVisualMomentSync()
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])
        XCTAssertEqual(store.loadVisualMoments().first?.caption, "Budget slide")
    }

    // MARK: - Text Read Off a Photo

    func testRecognizedLinesAreReadTopToBottomAndLeftToRight() {
        let lines = [
            YapRecognizedTextLine(text: "Ship Friday", confidence: 0.9, minX: 0.1, midY: 0.50, height: 0.06),
            YapRecognizedTextLine(text: "Owner: Maya", confidence: 0.9, minX: 0.6, midY: 0.51, height: 0.06),
            YapRecognizedTextLine(text: "LAUNCH PLAN", confidence: 1.0, minX: 0.1, midY: 0.85, height: 0.08),
            YapRecognizedTextLine(text: "QA sign-off", confidence: 0.8, minX: 0.1, midY: 0.30, height: 0.06),
            YapRecognizedTextLine(text: "xk#", confidence: 0.1, minX: 0.1, midY: 0.10, height: 0.06),
            YapRecognizedTextLine(text: "   ", confidence: 0.9, minX: 0.1, midY: 0.05, height: 0.06),
        ]
        XCTAssertEqual(
            YapVisualOCRText.assemble(lines),
            "LAUNCH PLAN\nShip Friday Owner: Maya\nQA sign-off"
        )
        XCTAssertNil(YapVisualOCRText.assemble([]))
        XCTAssertNil(YapVisualOCRText.clean("  \n \n"))
        XCTAssertEqual(YapVisualOCRText.clean(String(repeating: "a", count: 9_000))?.count, YapVisualOCRText.maxCharacters)
    }

    func testKeyLinesLoseTheirBulletsAndRepeats() {
        let text = """
        • Launch plan
        - Ship Friday
        2) QA sign-off
        10. Budget 42K
        ——
        x
        ship friday
        ✓ Hire two engineers
        """
        XCTAssertEqual(
            YapVisualOCRText.keyLines(text, limit: 10),
            ["Launch plan", "Ship Friday", "QA sign-off", "Budget 42K", "Hire two engineers"]
        )
        XCTAssertEqual(YapVisualOCRText.keyLines(text, limit: 2), ["Launch plan", "Ship Friday"])
        // A number that is not numbering stays.
        XCTAssertEqual(YapVisualOCRText.keyLines("2026 goals\n3.5x growth", limit: 5), ["2026 goals", "3.5x growth"])
        XCTAssertEqual(YapVisualOCRText.preview(text, lines: 2), "Launch plan · Ship Friday")
        XCTAssertLessThanOrEqual(YapVisualOCRText.preview(String(repeating: "word ", count: 200), limit: 60).count, 60)
    }

    // MARK: - Quick Catch-Up

    func testWhiteboardAndSlideTextJoinEveryCatchUpWindow() {
        let engine = YapQuickRecapEngine()
        let turns = [
            turn("Let's lock the launch scope so we can ship on Friday.", minutesAgo: 3, tags: [.decision]),
            turn("I will follow up with QA about the sign-off.", minutesAgo: 2, speaker: "Alex", tags: [.actionItem]),
        ]
        let board = moment(.whiteboard, minutesAgo: 4, ocr: "LAUNCH PLAN\n• Ship beta Friday\n• QA sign-off Thursday")
        let slide = moment(.slide, minutesAgo: 1, ocr: "Q3 Targets\nRevenue 42K", caption: "Budget slide")

        for window in YapCatchUpWindow.allCases {
            let summary = engine.summarize(turns: turns, window: window, now: now, visualMoments: [slide, board])
            XCTAssertFalse(summary.isPrivacyLocked)
            XCTAssertFalse(summary.isEmpty)
            XCTAssertEqual(summary.turnCount, 2)
            XCTAssertLessThanOrEqual(summary.bullets.count, 4)
            XCTAssertTrue(
                summary.bullets.contains("Whiteboard: LAUNCH PLAN · Ship beta Friday · QA sign-off Thursday"),
                "\(window): \(summary.bullets)"
            )
            XCTAssertTrue(
                summary.bullets.contains("Slide: Budget slide — Q3 Targets · Revenue 42K"),
                "\(window): \(summary.bullets)"
            )
            // What was said is still there, ahead of what was photographed.
            XCTAssertTrue(summary.bullets.first?.hasPrefix("Decision (Maya)") == true, "\(summary.bullets)")
            XCTAssertTrue(summary.headline.hasSuffix("· 2 visual notes"), summary.headline)
            XCTAssertTrue(summary.shareableText.contains("Ship beta Friday"))
        }
    }

    func testAPhotoIsOnlyInTheWindowsItWasTakenIn() {
        let engine = YapQuickRecapEngine()
        let board = moment(.whiteboard, minutesAgo: 12, ocr: "Architecture\nSync over Tailscale")
        let late = moment(.slide, minutesAgo: 20, ocr: "Too old for any window")
        let future = moment(.slide, minutesAgo: -5, ocr: "Clock went backwards")
        let moments = [board, late, future]

        XCTAssertTrue(engine.summarize(turns: [], window: .fiveMinutes, now: now, visualMoments: moments).isEmpty)
        XCTAssertTrue(engine.summarize(turns: [], window: .tenMinutes, now: now, visualMoments: moments).isEmpty)

        let fifteen = engine.summarize(turns: [], window: .fifteenMinutes, now: now, visualMoments: moments)
        XCTAssertEqual(fifteen.bullets, ["Whiteboard: Architecture · Sync over Tailscale"])
        // A summary of a photo alone, with nothing said, is not an empty one.
        XCTAssertFalse(fifteen.isEmpty)
        XCTAssertEqual(fifteen.turnCount, 0)
        XCTAssertEqual(fifteen.headline, "Visual notes · 1 whiteboard")
        XCTAssertTrue(fifteen.timeSpanDescription.hasPrefix("Last 15m · "), fifteen.timeSpanDescription)
    }

    func testAPhotoWithNothingToReadAddsNothing() {
        let engine = YapQuickRecapEngine()
        let blank = moment(.ambientPhoto, minutesAgo: 1)
        let spaces = moment(.whiteboard, minutesAgo: 1, ocr: "  \n ", caption: "  ")
        let summary = engine.summarize(turns: [], window: .tenMinutes, now: now, visualMoments: [blank, spaces])
        XCTAssertTrue(summary.isEmpty)
        XCTAssertEqual(summary.bullets, [])
        XCTAssertEqual(summary.headline, "Quiet last 10 min")
        XCTAssertNil(YapVisualCatchUp.bullet(for: blank))
    }

    func testAVoiceCaptionAloneMakesABullet() {
        let engine = YapQuickRecapEngine()
        let photo = moment(.ambientPhoto, minutesAgo: 2, caption: "  The new office\nlayout ")
        let summary = engine.summarize(turns: [], window: .fiveMinutes, now: now, visualMoments: [photo])
        XCTAssertEqual(summary.bullets, ["Photo: The new office layout"])
        XCTAssertEqual(summary.headline, "Visual notes · 1 photo")
    }

    func testPhotosNeverCrowdOutEverythingThatWasSaid() {
        let engine = YapQuickRecapEngine()
        let turns = (0..<8).map {
            turn("We decided to ship item number \($0) before the deadline on Friday.", minutesAgo: Double(9 - $0), tags: [.decision])
        }
        let boards = (0..<5).map { moment(.whiteboard, minutesAgo: Double(5 - $0), ocr: "Board \($0)\nItem \($0)") }
        let summary = engine.summarize(turns: turns, window: .tenMinutes, now: now, visualMoments: boards)
        XCTAssertEqual(summary.bullets.count, 4)
        XCTAssertEqual(summary.bullets.filter { $0.hasPrefix("Decision") }.count, 2)
        // The two newest boards, the older of them first.
        XCTAssertEqual(Array(summary.bullets.suffix(2)), ["Whiteboard: Board 3 · Item 3", "Whiteboard: Board 4 · Item 4"])
        XCTAssertTrue(summary.headline.hasSuffix("· 5 whiteboards"), summary.headline)
        for bullet in summary.bullets {
            XCTAssertLessThanOrEqual(bullet.count, 160)
        }

        let long = moment(.slide, minutesAgo: 1, ocr: String(repeating: "Quarterly revenue forecast ", count: 40))
        let bullet = YapVisualCatchUp.bullet(for: long)
        XCTAssertLessThanOrEqual(bullet?.count ?? .max, YapVisualCatchUp.bulletLength)
        XCTAssertTrue(bullet?.hasSuffix("…") == true)
    }

    func testPrivacyLockKeepsPhotosOutOfCatchUp() async {
        let asked = Counter()
        let secret = moment(.whiteboard, minutesAgo: 2, ocr: "ACQUISITION TARGET: NORTHWIND\nOffer 40M", caption: "Do not share")
        let engine = YapQuickRecapEngine(visualMomentSource: {
            asked.increment()
            return [secret]
        })
        let turns = [turn("We should keep this between us for now.", minutesAgo: 1)]

        for window in YapCatchUpWindow.allCases {
            let handed = engine.summarize(
                turns: turns, window: window, now: now, privacyLockEnabled: true, visualMoments: [secret]
            )
            let fetched = engine.summarize(turns: turns, window: window, now: now, privacyLockEnabled: true)
            let extractive = engine.summarizeExtractive(turns: turns, window: window, now: now, privacyLockEnabled: true)
            let rewritten = await engine.summarizeAsync(turns: turns, window: window, now: now, privacyLockEnabled: true)
            for summary in [handed, fetched, extractive, rewritten] {
                XCTAssertTrue(summary.isPrivacyLocked)
                XCTAssertEqual(summary.bullets, [])
                XCTAssertEqual(summary.headline, "Privacy Lock active")
                let everything = [summary.headline, summary.timeSpanDescription, summary.shareableText, summary.engineDescription]
                    .joined(separator: " ")
                for word in ["NORTHWIND", "40M", "Do not share", "Whiteboard", "visual"] {
                    XCTAssertFalse(everything.contains(word), "\(word) leaked into a locked \(window) summary")
                }
            }
        }
        // Locked, the photos were not even read.
        XCTAssertEqual(asked.value, 0)

        // The summary made while unlocked is not what a locked request gets from the cache.
        let open = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertTrue(open.bullets.contains { $0.contains("NORTHWIND") })
        XCTAssertEqual(asked.value, 1)
        let lockedAgain = engine.summarize(turns: turns, window: .fiveMinutes, now: now, privacyLockEnabled: true)
        XCTAssertEqual(lockedAgain.bullets, [])
        // And nothing is added to a summary that is already locked.
        XCTAssertEqual(YapVisualCatchUp.folding([secret], into: lockedAgain), lockedAgain)
    }

    func testTheEngineFetchesPhotosItIsNotHanded() {
        let box = MomentBox([moment(.slide, minutesAgo: 1, ocr: "Roadmap\nPhase one")])
        let engine = YapQuickRecapEngine(visualMomentSource: { box.value })
        let turns = [turn("Here is where we are on the roadmap this quarter.", minutesAgo: 2)]

        let first = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertTrue(first.bullets.contains("Slide: Roadmap · Phase one"), "\(first.bullets)")
        XCTAssertEqual(engine.summarizeExtractive(turns: turns, window: .fiveMinutes, now: now).bullets, first.bullets)

        // A caption added to the photo shows up: the cached summary is not reused.
        box.value[0].caption = "Next quarter"
        let second = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertTrue(second.bullets.contains("Slide: Next quarter — Roadmap · Phase one"), "\(second.bullets)")

        // The photo deleted: back to what was said alone.
        box.value = []
        let third = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(third.bullets.count, 1)
        XCTAssertFalse(third.headline.contains("slide"))

        // Photos handed over win over the ones the engine would fetch.
        box.value = [moment(.slide, minutesAgo: 1, ocr: "From the source")]
        let handed = engine.summarize(turns: turns, window: .fiveMinutes, now: now, visualMoments: [])
        XCTAssertFalse(handed.bullets.contains { $0.contains("From the source") })
    }

    func testAnEngineWithoutPhotosSummarizesAsBefore() {
        let turns = YapSharedStore.makeSampleConversation(now: now)
        let plain = YapQuickRecapEngine().summarize(turns: turns, window: .fifteenMinutes, now: now)
        let empty = YapQuickRecapEngine(visualMomentSource: { [] }).summarize(turns: turns, window: .fifteenMinutes, now: now)
        XCTAssertEqual(plain, empty)
        XCTAssertEqual(plain.bullets.count, 4)
        XCTAssertEqual(plain.turnCount, 6)
    }

    // MARK: - Real-Photo Day Covers

    func testACoverPhotoBecomesItsDaysAlbumArt() throws {
        let cover = moment(.dayCover, minutesAgo: 30, caption: "Sunset from the roof", cover: true, palette: teal)
        let other = moment(.ambientPhoto, minutesAgo: 10, palette: nil)
        let today = YapVibesDates.dayKey(for: now, calendar: utc)

        let snapshot = YapLocalVibesBuilder.snapshot(
            mac: nil,
            turns: [turn("We wrapped up the planning session nicely.", minutesAgo: 20)],
            dictations: [],
            visualMoments: [other, cover],
            privacyLockEnabled: false,
            now: now,
            calendar: utc
        )

        let day = try XCTUnwrap(snapshot.days.first { $0.date == today })
        XCTAssertEqual(day.localCoverFilename, cover.imageFilename)
        XCTAssertEqual(day.palette, teal)
        XCTAssertEqual(day.caption, "Sunset from the roof")
        // The rest of the day is what it was.
        XCTAssertEqual(day.turnCount, 1)
        XCTAssertEqual(day.meetingCount, 1)
    }

    func testADayWithNothingButACoverStillShowsIt() throws {
        let threeDaysAgo = moment(.dayCover, minutesAgo: 60 * 24 * 3, cover: true, palette: teal)
        let key = YapVibesDates.dayKey(for: threeDaysAgo.capturedAt, calendar: utc)

        let snapshot = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [threeDaysAgo],
            privacyLockEnabled: false, now: now, calendar: utc
        )

        XCTAssertEqual(snapshot.days.map(\.date), [key])
        let day = try XCTUnwrap(snapshot.days.first)
        XCTAssertEqual(day.localCoverFilename, threeDaysAgo.imageFilename)
        XCTAssertEqual(day.palette, teal)
        XCTAssertEqual(day.turnCount, 0)
        XCTAssertFalse(day.title.isEmpty)
        XCTAssertFalse(snapshot.isEmpty)
    }

    func testAPhotoThatIsNotACoverChangesNothing() {
        let plain = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        let withPhoto = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [moment(.whiteboard, ocr: "Notes", palette: teal)],
            privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(plain, withPhoto)
        XCTAssertTrue(withPhoto.days.isEmpty)
    }

    func testTheRealPhotoWinsOverTheMacsCoverForThatDay() throws {
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let yesterdayDate = now.addingTimeInterval(-86_400)
        let yesterday = YapVibesDates.dayKey(for: yesterdayDate, calendar: utc)
        let macPalette = YapVibesPalette(
            dominant: YapVibesRGBColor(r: 0.8, g: 0.2, b: 0.2),
            secondary: YapVibesRGBColor(r: 0.4, g: 0.1, b: 0.1),
            accent: YapVibesRGBColor(r: 1, g: 0.6, b: 0.6)
        )
        let artwork = String(repeating: "ab", count: 16)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now),
            macName: "Studio",
            timeZone: "UTC",
            days: [
                YapVibesDay(
                    date: today, title: "Mac Today", caption: "Painted by the Mac", chillScore: 71, turnCount: 12,
                    palette: macPalette, artworkId: artwork, artworkEtag: "v1", localCoverFilename: "not-a-photo"
                ),
                YapVibesDay(date: yesterday, title: "Mac Yesterday", palette: macPalette, artworkId: artwork),
            ]
        )
        let cover = moment(.ambientPhoto, minutesAgo: 15, caption: "Team lunch", cover: true, palette: teal)

        let snapshot = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [cover],
            privacyLockEnabled: false, now: now, calendar: utc
        )

        let day = try XCTUnwrap(snapshot.days.first { $0.date == today })
        XCTAssertEqual(day.localCoverFilename, cover.imageFilename)
        XCTAssertEqual(day.palette, teal)
        // Everything else about the day is still the Mac's, its own caption included.
        XCTAssertEqual(day.title, "Mac Today")
        XCTAssertEqual(day.caption, "Painted by the Mac")
        XCTAssertEqual(day.chillScore, 71)
        XCTAssertEqual(day.turnCount, 12)
        XCTAssertEqual(day.artworkId, artwork)

        // A day without a photo keeps the Mac's cover and colors, and names no local file.
        let other = try XCTUnwrap(snapshot.days.first { $0.date == yesterday })
        XCTAssertNil(other.localCoverFilename)
        XCTAssertEqual(other.palette, macPalette)
        XCTAssertEqual(other.artworkId, artwork)
        XCTAssertEqual(snapshot.days.map(\.date), [today, yesterday])
    }

    func testTheNewestCoverOfADayWinsAndOldOnesAreLeftOut() throws {
        let early = moment(.ambientPhoto, minutesAgo: 120, cover: true, palette: nil)
        let late = moment(.ambientPhoto, minutesAgo: 10, cover: true, palette: teal)
        let ancient = moment(.ambientPhoto, minutesAgo: 60 * 24 * 45, cover: true, palette: teal)

        let snapshot = YapLocalVibesBuilder.applyingDayCovers(
            to: YapVibesSnapshot(generatedAt: ""),
            moments: [late, early, ancient],
            privacyLockEnabled: false,
            now: now,
            calendar: utc
        )

        XCTAssertEqual(snapshot.days.count, 1)
        XCTAssertEqual(snapshot.days.first?.localCoverFilename, late.imageFilename)
        XCTAssertEqual(snapshot.days.first?.palette, teal)
    }

    func testPrivacyLockKeepsWritingOffTheCover() throws {
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", caption: "Keep quiet", cover: true, palette: teal)
        let locked = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        let day = try XCTUnwrap(locked.days.first)
        XCTAssertNil(day.localCoverFilename)
        XCTAssertNil(day.caption)
        // The colors say nothing about what was written.
        XCTAssertEqual(day.palette, teal)

        // A picture with no writing in it is still a cover, without what was said about it.
        let view = moment(.dayCover, minutesAgo: 60 * 24, caption: "Do not show", cover: true, palette: teal)
        let lockedView = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [view],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertEqual(lockedView.days.first?.localCoverFilename, view.imageFilename)
        XCTAssertNil(lockedView.days.first?.caption)

        // Unlocked, the whiteboard is the cover again.
        let open = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(open.days.first?.localCoverFilename, board.imageFilename)
        XCTAssertEqual(open.days.first?.caption, "Keep quiet")
    }

    func testADayNeverNamesAFileOutsideThePhotos() throws {
        let json = """
        {"date":"2027-01-15","title":"A day","localCoverFilename":"../../Library/Preferences/x.jpg"}
        """
        XCTAssertNil(try JSONDecoder().decode(YapVibesDay.self, from: Data(json.utf8)).localCoverFilename)

        let name = YapVisualMoment.imageFilename(for: UUID())
        let good = """
        {"date":"2027-01-15","title":"A day","localCoverFilename":"\(name)"}
        """
        let day = try JSONDecoder().decode(YapVibesDay.self, from: Data(good.utf8))
        XCTAssertEqual(day.localCoverFilename, name)
        XCTAssertEqual(try JSONDecoder().decode(YapVibesDay.self, from: JSONEncoder().encode(day)), day)
    }

    // MARK: - Photo Processing

    func testAPhotoIsStoredSmallEnough() throws {
        let board = renderWhiteboard([("LAUNCH PLAN", Self.color(0.1, 0.1, 0.5))], width: 4_032, height: 3_024)
        let prepared = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: board))

        XCTAssertEqual(max(prepared.pixelWidth, prepared.pixelHeight), YapVisualImageProcessor.maxLongEdge)
        XCTAssertEqual(prepared.pixelWidth, 1_600)
        XCTAssertEqual(prepared.pixelHeight, 1_200)
        XCTAssertLessThanOrEqual(prepared.jpegData.count, YapVisualImageProcessor.maxBytes)
        // A JPEG: FF D8 FF.
        XCTAssertEqual(Array(prepared.jpegData.prefix(3)), [0xFF, 0xD8, 0xFF])

        // From the file a camera would hand over, the result is the same size.
        let original = try XCTUnwrap(YapVisualImageProcessor.jpegData(board, quality: 0.95))
        let fromFile = try XCTUnwrap(YapVisualImageProcessor.prepare(imageData: original))
        XCTAssertEqual(fromFile.pixelWidth, 1_600)
        XCTAssertEqual(fromFile.pixelHeight, 1_200)
        XCTAssertLessThanOrEqual(fromFile.jpegData.count, YapVisualImageProcessor.maxBytes)

        // A small photo is not blown up.
        let small = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: renderWhiteboard([], width: 640, height: 480)))
        XCTAssertEqual(small.pixelWidth, 640)
        XCTAssertEqual(small.pixelHeight, 480)

        XCTAssertNil(YapVisualImageProcessor.prepare(imageData: Data()))
        XCTAssertNil(YapVisualImageProcessor.prepare(imageData: Data("not an image".utf8)))
    }

    func testAPhotoThatCompressesBadlyStillFitsInAMegabyte() throws {
        let noise = renderNoise(width: 2_400, height: 1_800)
        // At full size and quality 0.80 this is well over the limit.
        let untouched = try XCTUnwrap(YapVisualImageProcessor.jpegData(noise, quality: 0.80))
        XCTAssertGreaterThan(untouched.count, YapVisualImageProcessor.maxBytes)

        let prepared = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: noise))
        XCTAssertLessThanOrEqual(prepared.jpegData.count, YapVisualImageProcessor.maxBytes)
        XCTAssertLessThanOrEqual(max(prepared.pixelWidth, prepared.pixelHeight), YapVisualImageProcessor.maxLongEdge)

        // And its Base64, with text, fits the Mac's request limit.
        let upload = YapMediaUploadRequest(
            moment: moment(.whiteboard, ocr: String(repeating: "x", count: YapVisualOCRText.maxCharacters)),
            jpegData: prepared.jpegData
        )
        let body = try YapVisualMediaClient.httpRequest(token: "t", upload: upload).body
        XCTAssertLessThanOrEqual(body.count, YapMediaUploadRequest.maxBodyBytes)
    }

    func testAPhotosColorsAreItsOwn() throws {
        let board = renderWhiteboard([
            ("LAUNCH PLAN", Self.color(0.05, 0.15, 0.75)),
            ("SHIP FRIDAY", Self.color(0.05, 0.15, 0.75)),
            ("RISKS", Self.color(0.85, 0.1, 0.1)),
        ], fontSize: 150)
        let palette = try XCTUnwrap(YapVisualImageProcessor.palette(cgImage: board))
        // Most of a whiteboard is the board.
        XCTAssertGreaterThan(palette.dominant.luminance, 0.8)
        XCTAssertNotEqual(palette.secondary, palette.dominant)
        // The blue marker there is most of is the accent.
        XCTAssertGreaterThan(palette.accent.b, palette.accent.r + 0.3)
        // The same photo always gives the same colors, also after it has been stored.
        XCTAssertEqual(YapVisualImageProcessor.palette(cgImage: board), palette)
        let stored = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: board))
        XCTAssertGreaterThan(try XCTUnwrap(YapVisualImageProcessor.palette(jpegData: stored.jpegData)).dominant.luminance, 0.8)

        // Half deep blue, a third orange, the rest dark: blue leads, orange is the accent, and
        // the dark is what is left.
        let context = CGContext(
            data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: Self.srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(Self.color(0.08, 0.08, 0.1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        context.setFillColor(Self.color(0.1, 0.2, 0.8))
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 200))
        context.setFillColor(Self.color(1.0, 0.5, 0.05))
        context.fill(CGRect(x: 160, y: 0, width: 90, height: 200))
        let blocks = try XCTUnwrap(YapVisualImageProcessor.palette(cgImage: context.makeImage()!))
        XCTAssertGreaterThan(blocks.dominant.b, 0.6)
        XCTAssertLessThan(blocks.dominant.r, 0.3)
        XCTAssertGreaterThan(blocks.accent.r, 0.8)
        XCTAssertLessThan(blocks.accent.b, 0.3)
        XCTAssertLessThan(blocks.secondary.luminance, 0.15)

        // One flat color still gives three, so a card is never a flat rectangle.
        context.setFillColor(Self.color(0.2, 0.2, 0.2))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let flat = try XCTUnwrap(YapVisualImageProcessor.palette(cgImage: context.makeImage()!))
        XCTAssertNotEqual(flat.secondary, flat.dominant)
        XCTAssertNotEqual(flat.accent, flat.secondary)
    }

    // MARK: - Reading a Real Whiteboard (Apple Vision)

    /// The whole way from a photo to Catch-Up, with the real recognizer: a whiteboard is
    /// drawn, stored as Yap stores a photo, read by Vision, and summarized.
    func testVisionReadsARenderedWhiteboardIntoCatchUp() throws {
        let board = renderWhiteboard([
            ("LAUNCH PLAN", Self.color(0.05, 0.1, 0.55)),
            ("Ship beta Friday", Self.color(0.1, 0.1, 0.1)),
            ("QA sign-off Thursday", Self.color(0.1, 0.1, 0.1)),
            ("Budget 42K approved", Self.color(0.75, 0.1, 0.1)),
        ])
        let stored = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: board))

        let lines = try YapVisualTextRecognizer.recognizeLines(in: try XCTUnwrap(YapVisualImageProcessor.decode(stored.jpegData)))
        XCTAssertGreaterThanOrEqual(lines.count, 4)
        for line in lines {
            XCTAssertTrue((0...1).contains(line.midY) && (0...1).contains(line.minX), "\(line)")
        }

        let text = try XCTUnwrap(YapVisualTextRecognizer.recognizeText(jpegData: stored.jpegData))
        let read = text.components(separatedBy: "\n")
        XCTAssertEqual(read.count, 4, text)
        // Top to bottom, as written.
        for (line, expected) in zip(read, ["launch plan", "ship beta friday", "qa sign-off thursday", "budget 42k approved"]) {
            XCTAssertEqual(line.lowercased(), expected)
        }

        let captured = moment(
            .whiteboard, minutesAgo: 2, ocr: text, palette: YapVisualImageProcessor.palette(jpegData: stored.jpegData)
        )
        XCTAssertGreaterThan(try XCTUnwrap(captured.dominantPalette).dominant.luminance, 0.8)
        let summary = YapQuickRecapEngine().summarize(turns: [], window: .fiveMinutes, now: now, visualMoments: [captured])
        XCTAssertEqual(summary.bullets.count, 1)
        let bullet = try XCTUnwrap(summary.bullets.first).lowercased()
        XCTAssertTrue(bullet.hasPrefix("whiteboard: launch plan · ship beta friday"), bullet)
        XCTAssertTrue(bullet.contains("budget 42k approved"), bullet)

        // A board with nothing on it reads as nothing.
        let empty = try XCTUnwrap(YapVisualImageProcessor.prepare(cgImage: renderWhiteboard([])))
        XCTAssertNil(YapVisualTextRecognizer.recognizeText(jpegData: empty.jpegData))
        XCTAssertNil(YapVisualTextRecognizer.recognizeText(jpegData: Data("not a photo".utf8)))
    }

    // MARK: - `POST /v1/media`

    private final class ScriptedTransport: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(request: YapHTTPRequest, endpoint: YapSyncEndpoint, timeout: TimeInterval)] = []
        private let script: @Sendable (YapSyncEndpoint) throws -> YapHTTPResponse

        init(script: @escaping @Sendable (YapSyncEndpoint) throws -> YapHTTPResponse) {
            self.script = script
        }

        var calls: [(request: YapHTTPRequest, endpoint: YapSyncEndpoint, timeout: TimeInterval)] {
            lock.lock()
            defer { lock.unlock() }
            return sent
        }

        private func record(_ request: YapHTTPRequest, _ endpoint: YapSyncEndpoint, _ timeout: TimeInterval) {
            lock.lock()
            sent.append((request, endpoint, timeout))
            lock.unlock()
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            record(request, endpoint, timeout)
            return try script(endpoint)
        }
    }

    private func json(_ text: String, status: Int = 200) -> YapHTTPResponse {
        YapHTTPResponse(status: status, body: Data(text.utf8))
    }

    /// The id the photo in question was sent under.
    private let sentID = "0A1B2C3D-0000-4000-8000-00000000ABCD"

    /// What the Mac's answer means for the photo sent under `sentID`.
    private func outcome(_ text: String, status: Int = 200) -> YapMediaUploadOutcome {
        YapVisualMediaClient.outcome(for: json(text, status: status), sentID: sentID)
    }

    func testTheMediaRequestIsExactlyWhatTheMacExpects() throws {
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
        let meeting = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let item = moment(.whiteboard, minutesAgo: 5, ocr: " Launch plan\nShip Friday ", caption: "From standup", cover: true, meeting: meeting, id: id)

        let upload = YapMediaUploadRequest(moment: item, jpegData: photo)
        let request = try YapVisualMediaClient.httpRequest(token: "secret-token", upload: upload)

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/media")
        XCTAssertEqual(request.headers["Authorization"], "Bearer secret-token")
        let wire = String(decoding: request.serialized(hostHeader: "mac.local:48391"), as: UTF8.self)
        XCTAssertTrue(wire.hasPrefix("POST /v1/media HTTP/1.1\r\n"))
        XCTAssertTrue(wire.contains("Content-Type: application/json\r\n"))
        XCTAssertTrue(wire.contains("Content-Length: \(request.body.count)\r\n"))

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        // No `dateKey`: the Mac works the day out from `capturedAt`, in its own time zone.
        XCTAssertEqual(
            Set(object.keys),
            ["id", "momentId", "capturedAt", "kind", "meetingId", "caption", "ocrText", "useAsDayCover", "mimeType", "imageBase64"]
        )
        XCTAssertEqual(object["id"] as? String, "0A1B2C3D-0000-4000-8000-00000000ABCD")
        XCTAssertEqual(object["momentId"] as? String, "0A1B2C3D-0000-4000-8000-00000000ABCD")
        XCTAssertEqual(object["capturedAt"] as? String, "2027-01-15T07:55:00.000Z")
        XCTAssertEqual(object["kind"] as? String, "whiteboard")
        XCTAssertNil(object["dateKey"])
        XCTAssertEqual(object["meetingId"] as? String, "11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(object["caption"] as? String, "From standup")
        XCTAssertEqual(object["ocrText"] as? String, "Launch plan\nShip Friday")
        XCTAssertEqual(object["useAsDayCover"] as? Bool, true)
        XCTAssertEqual(object["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(object["imageBase64"] as? String, photo.base64EncodedString())
        XCTAssertEqual(Data(base64Encoded: upload.imageBase64), photo)
        XCTAssertEqual(try JSONDecoder().decode(YapMediaUploadRequest.self, from: request.body), upload)
    }

    func testWhatAPhotoDoesNotHaveIsLeftOutOfTheRequest() throws {
        let plain = moment(.ambientPhoto, ocr: "  ", caption: nil)
        let body = try YapVisualMediaClient.httpRequest(
            token: "t", upload: YapMediaUploadRequest(moment: plain, jpegData: bytes(4))
        ).body
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys),
            ["id", "momentId", "capturedAt", "kind", "useAsDayCover", "mimeType", "imageBase64"]
        )
        XCTAssertEqual(object["kind"] as? String, "ambientPhoto")
        XCTAssertEqual(object["useAsDayCover"] as? Bool, false)
        XCTAssertEqual(YapMediaUploadRequest(moment: moment(.dayCover), jpegData: bytes(1)).kind, "dayCover")
        XCTAssertEqual(YapMediaUploadRequest(moment: moment(.slide), jpegData: bytes(1)).kind, "slide")

        let wordy = moment(.slide, caption: String(repeating: "c", count: 2_000))
        XCTAssertEqual(
            YapMediaUploadRequest(moment: wordy, jpegData: bytes(1)).caption?.count,
            YapMediaUploadRequest.maxCaptionCharacters
        )
    }

    func testTheMacsAnswerIsRead() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(
            try decoder.decode(YapMediaUploadResponse.self, from: Data(#"{"saved":true}"#.utf8)),
            YapMediaUploadResponse(saved: true)
        )
        XCTAssertEqual(
            try decoder.decode(YapMediaUploadResponse.self, from: Data(#"{"saved":false,"vaultLocked":true}"#.utf8)),
            YapMediaUploadResponse(saved: false, vaultLocked: true)
        )
        let byReason = try decoder.decode(YapMediaUploadResponse.self, from: Data(#"{"saved":false,"reason":"vaultLocked"}"#.utf8))
        XCTAssertTrue(byReason.vaultLocked)
        XCTAssertEqual(byReason.saved, false)
        // An answer with nothing in it does not say whether anything was saved.
        XCTAssertEqual(try decoder.decode(YapMediaUploadResponse.self, from: Data("{}".utf8)), YapMediaUploadResponse(saved: nil))
        XCTAssertNil(try decoder.decode(YapMediaUploadResponse.self, from: Data(#"{"saved":"true"}"#.utf8)).saved)

        XCTAssertEqual(outcome(#"{"id":"\#(sentID)","saved":true}"#), .saved)
        XCTAssertEqual(outcome(#"{"id":"\#(sentID)","saved":true,"macName":"Studio","extra":1}"#), .saved)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"saved":false,"vaultLocked":true}"#), sentID: sentID), .vaultLocked)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"saved":false,"reason":"vaultLocked"}"#), sentID: sentID), .vaultLocked)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"vaultLocked":true}"#, status: 423), sentID: sentID), .vaultLocked)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"error":"Vault is locked"}"#, status: 423), sentID: sentID), .vaultLocked)
        // Only a status gives a photo up. A `200` that saved nothing is tried again.
        XCTAssertEqual(outcome(#"{"id":"\#(sentID)","saved":false,"reason":"tooLarge"}"#), .transientFailure(reason: "tooLarge"))
        // Something answered that was not Yap. The photo is not at fault.
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json("<html>", status: 200), sentID: sentID), .transientFailure(reason: "badResponse"))
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"error":"Unauthorized"}"#, status: 401), sentID: sentID), .unauthorized)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json("", status: 403), sentID: sentID), .unauthorized)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json(#"{"error":"Not found"}"#, status: 404), sentID: sentID), .unsupported)
        XCTAssertEqual(YapVisualMediaClient.outcome(for: json("", status: 500), sentID: sentID), .transientFailure(reason: "http_500"))

        XCTAssertTrue(YapMediaUploadOutcome.saved.didSave)
        XCTAssertFalse(YapMediaUploadOutcome.saved.shouldRetry)
        // A locked vault is not a failure: the photo waits and goes again.
        XCTAssertFalse(YapMediaUploadOutcome.vaultLocked.didSave)
        XCTAssertTrue(YapMediaUploadOutcome.vaultLocked.shouldRetry)
        XCTAssertTrue(YapMediaUploadOutcome.unreachable.shouldRetry)
        XCTAssertTrue(YapMediaUploadOutcome.unsupported.shouldRetry)
        XCTAssertTrue(YapMediaUploadOutcome.transientFailure(reason: "http_503").shouldRetry)
        XCTAssertFalse(YapMediaUploadOutcome.rejected(reason: "tooLarge").shouldRetry)
        XCTAssertFalse(YapMediaUploadOutcome.unauthorized.shouldRetry)
    }

    func testAPhotoIsSentToTheFirstAddressThatAnswers() async throws {
        let away = YapSyncEndpoint(host: "10.0.0.9", port: 48_391)
        let home = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let never = YapSyncEndpoint(host: "unused.local", port: 48_391)
        let item = moment(.slide, ocr: "Roadmap")
        let upload = YapMediaUploadRequest(moment: item, jpegData: bytes(32))
        let answer = Data(#"{"id":"\#(upload.id)","saved":true}"#.utf8)
        let transport = ScriptedTransport { endpoint in
            if endpoint == away { throw YapPeerSyncError.unreachable("down") }
            return YapHTTPResponse(status: 200, body: answer)
        }
        let client = YapVisualMediaClient(transport: transport, timeout: 20)

        let result = await client.upload(upload, candidates: [away, home, never], token: "tok")

        XCTAssertEqual(result.outcome, .saved)
        XCTAssertEqual(result.reached, home)
        XCTAssertEqual(transport.calls.map(\.endpoint), [away, home])
        XCTAssertEqual(transport.calls.map(\.timeout), [20, 20])
        XCTAssertEqual(transport.calls.last?.request.path, "/v1/media")
        XCTAssertEqual(try JSONDecoder().decode(YapMediaUploadRequest.self, from: try XCTUnwrap(transport.calls.last?.request.body)), upload)

        // Nothing answers: unreachable, and the photo stays pending.
        let dead = ScriptedTransport { _ in throw YapPeerSyncError.timedOut }
        let none = await YapVisualMediaClient(transport: dead).upload(upload, candidates: [away, home], token: "tok")
        XCTAssertEqual(none.outcome, .unreachable)
        XCTAssertNil(none.reached)
        XCTAssertEqual(dead.calls.count, 2)
        let nowhere = await YapVisualMediaClient(transport: dead).upload(upload, candidates: [], token: "tok")
        XCTAssertEqual(nowhere.outcome, .unreachable)
    }

    func testALockedVaultStopsAtTheMacThatSaidSo() async {
        let first = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let second = YapSyncEndpoint(host: "100.64.0.2", port: 48_391)
        let transport = ScriptedTransport { _ in
            YapHTTPResponse(status: 200, body: Data(#"{"saved":false,"vaultLocked":true}"#.utf8))
        }
        let upload = YapMediaUploadRequest(moment: moment(), jpegData: bytes(8))
        let result = await YapVisualMediaClient(transport: transport).upload(upload, candidates: [first, second], token: "tok")
        XCTAssertEqual(result.outcome, .vaultLocked)
        XCTAssertEqual(result.reached, first)
        // The Mac answered: the other address is the same Mac and is not asked.
        XCTAssertEqual(transport.calls.count, 1)
    }

    func testARequestOverTheMacsLimitIsNeverSent() async throws {
        let transport = ScriptedTransport { _ in YapHTTPResponse(status: 200, body: Data(#"{"saved":true}"#.utf8)) }
        let huge = YapMediaUploadRequest(moment: moment(), jpegData: bytes(1_700_000))
        let result = try await YapVisualMediaClient(transport: transport)
            .upload(huge, to: YapSyncEndpoint(host: "studio.local", port: 48_391), token: "tok")
        XCTAssertEqual(result.outcome, .rejected(reason: "tooLarge"))
        XCTAssertTrue(transport.calls.isEmpty)
    }

    func testTheUploadLogSaysNothingThatWasWrittenOrSaid() {
        let secret = moment(.whiteboard, ocr: "ACQUISITION TARGET NORTHWIND", caption: "Board only", cover: true)
        let fields = YapMediaUploadLog.fields(moment: secret, bytes: 412_345, outcome: .saved, milliseconds: 180)
        let values = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value) })
        XCTAssertEqual(fields.map(\.key), ["kind", "bytes", "ocr_chars", "caption_chars", "cover", "saved", "outcome", "reason", "ms"])
        XCTAssertEqual(values["kind"] as? String, "whiteboard")
        XCTAssertEqual(values["bytes"] as? Int, 412_345)
        XCTAssertEqual(values["ocr_chars"] as? Int, 28)
        XCTAssertEqual(values["caption_chars"] as? Int, 10)
        XCTAssertEqual(values["saved"] as? Bool, true)

        let line = fields.map { "\($0.key)=\($0.value.map { "\($0)" } ?? "")" }.joined(separator: " ")
        for word in ["NORTHWIND", "ACQUISITION", "Board only", secret.imageFilename, secret.id.uuidString] {
            XCTAssertFalse(line.contains(word), "\(word) is in the log line: \(line)")
        }
        XCTAssertTrue(line.hasPrefix("kind=whiteboard bytes=412345 ocr_chars=28 "), line)

        let locked = YapMediaUploadLog.fields(moment: secret, bytes: 1, outcome: .vaultLocked)
        let lockedValues = Dictionary(uniqueKeysWithValues: locked.map { ($0.key, $0.value) })
        XCTAssertEqual(lockedValues["saved"] as? Bool, false)
        XCTAssertEqual(lockedValues["outcome"] as? String, "vault_locked")

        // Why an upload failed is logged as a code. Whatever the Mac wrote is not copied out.
        let busy = YapMediaUploadLog.fields(moment: secret, bytes: 1, outcome: .transientFailure(reason: "http_503"))
        let busyValues = Dictionary(uniqueKeysWithValues: busy.map { ($0.key, $0.value) })
        XCTAssertEqual(busyValues["outcome"] as? String, "transient_failure")
        XCTAssertEqual(busyValues["reason"] as? String, "http_503")
        XCTAssertEqual(YapMediaUploadOutcome.rejected(reason: "tooLarge").diagnosticReason, "tooLarge")
        XCTAssertEqual(
            YapMediaUploadOutcome.rejected(reason: "Board says: NORTHWIND deal is off").diagnosticReason, "other"
        )
        XCTAssertEqual(YapMediaUploadOutcome.rejected(reason: "NORTHWIND deal").diagnosticReason, "other")
        XCTAssertNil(YapMediaUploadOutcome.saved.diagnosticReason)
    }

    // MARK: - The Wire, as the Mac Reads It

    /// `PhoneSyncMediaRequest` on the Mac (`native/Sources/yap-helper/PhoneSyncMedia.swift`),
    /// copied field for field with the same strictness: `capturedAt` is a `String` and has
    /// to be there, `dateKey` may be missing. A body this cannot decode is a 400 on the Mac.
    private struct MacMediaRequest: Decodable {
        var id: String
        var capturedAt: String
        var kind: String
        var dateKey: String?
        var meetingId: String?
        var caption: String?
        var ocrText: String?
        var useAsDayCover: Bool
        var mimeType: String
        var imageBase64: String

        enum CodingKeys: String, CodingKey {
            case id, capturedAt, kind, dateKey, meetingId, caption, ocrText, useAsDayCover, mimeType, imageBase64
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            capturedAt = try c.decode(String.self, forKey: .capturedAt)
            kind = try c.decode(String.self, forKey: .kind)
            dateKey = try? c.decodeIfPresent(String.self, forKey: .dateKey)
            meetingId = try? c.decodeIfPresent(String.self, forKey: .meetingId)
            caption = try? c.decodeIfPresent(String.self, forKey: .caption)
            ocrText = try? c.decodeIfPresent(String.self, forKey: .ocrText)
            useAsDayCover = (try? c.decodeIfPresent(Bool.self, forKey: .useAsDayCover)) ?? false
            mimeType = try c.decode(String.self, forKey: .mimeType)
            imageBase64 = try c.decode(String.self, forKey: .imageBase64)
        }

        /// `QuickRecapCollector.parseISO8601` on the Mac: with a fraction first, then without.
        static func parseISO8601(_ raw: String) -> Date? {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: raw) { return date }
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            return standard.date(from: raw)
        }
    }

    func testCapturedAtGoesToTheMacAsAnISO8601String() throws {
        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
        // 2027-01-15T07:55:00Z and a quarter of a second.
        let taken = Date(timeIntervalSince1970: 1_799_999_700.25)
        let item = YapVisualMoment(id: id, capturedAt: taken, kind: .slide, calendar: utc)
        let body = try YapVisualMediaClient.httpRequest(
            token: "t", upload: YapMediaUploadRequest(moment: item, jpegData: bytes(4))
        ).body

        // The exact text on the wire: a quoted ISO 8601 string, never a number.
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains(#""capturedAt":"2027-01-15T07:55:00.250Z""#), text)
        XCTAssertFalse(text.contains(#""capturedAt":1"#), text)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertTrue(object["capturedAt"] is String)
        XCTAssertFalse(object["capturedAt"] is NSNumber)

        // The Mac decodes the body, and reads the same instant out of it.
        let mac = try JSONDecoder().decode(MacMediaRequest.self, from: body)
        XCTAssertEqual(mac.capturedAt, "2027-01-15T07:55:00.250Z")
        XCTAssertEqual(MacMediaRequest.parseISO8601(mac.capturedAt), taken)
        XCTAssertEqual(mac.id, "0A1B2C3D-0000-4000-8000-00000000ABCD")
        XCTAssertEqual(mac.kind, "slide")
        XCTAssertEqual(mac.mimeType, "image/jpeg")
        XCTAssertNil(mac.dateKey)

        // And back on this side.
        let decoded = try JSONDecoder().decode(YapMediaUploadRequest.self, from: body)
        XCTAssertEqual(decoded.capturedAt, "2027-01-15T07:55:00.250Z")
        XCTAssertEqual(YapMediaTimestamp.date(from: decoded.capturedAt), taken)

        // Whole seconds are written with their zeros, and the Mac's own way of writing a
        // time (no fraction) is read too.
        XCTAssertEqual(YapMediaTimestamp.string(from: now), "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(YapMediaTimestamp.date(from: "2027-01-15T08:00:00Z"), now)
        XCTAssertEqual(YapMediaTimestamp.date(from: "2027-01-15T00:00:00.000-08:00"), now)
        XCTAssertNil(YapMediaTimestamp.date(from: "1800000000"))

        // What the old build sent, a number, is exactly what the Mac cannot decode.
        let epoch = #"{"id":"0A1B2C3D-0000-4000-8000-00000000ABCD","capturedAt":1799999700.25,"kind":"slide","useAsDayCover":false,"mimeType":"image/jpeg","imageBase64":"WlpaWg=="}"#
        XCTAssertThrowsError(try JSONDecoder().decode(MacMediaRequest.self, from: Data(epoch.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(YapMediaUploadRequest.self, from: Data(epoch.utf8)))
    }

    func testTheDayIsLeftForTheMacToWorkOut() throws {
        // 23:30 on the 14th in Los Angeles is 07:30 on the 15th in UTC: the iPhone's day
        // is not the Mac's.
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let late = YapVisualMoment(capturedAt: now.addingTimeInterval(-1_800), kind: .whiteboard, calendar: pacific)
        XCTAssertEqual(late.dateKey, "2027-01-14")
        XCTAssertEqual(YapVibesDates.dayKey(for: late.capturedAt, calendar: utc), "2027-01-15")

        let body = try YapVisualMediaClient.httpRequest(
            token: "t", upload: YapMediaUploadRequest(moment: late, jpegData: bytes(4))
        ).body
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(object["dateKey"])
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("dateKey"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("2027-01-14"))
        XCTAssertNil(try JSONDecoder().decode(MacMediaRequest.self, from: body).dateKey)
        // The iPhone still groups the photo by its own day.
        XCTAssertEqual(late.dateKey, "2027-01-14")
    }

    // MARK: - One Id per Version

    func testARetrySendsTheSameIdAndAnEditSendsANewOne() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.slide, ocr: "Q3 targets")
        store.addVisualMoment(item, jpegData: bytes(8))
        func wireID() throws -> String {
            let pending = try XCTUnwrap(store.pendingVisualMoments().first)
            return YapMediaUploadRequest(moment: pending, jpegData: bytes(8)).id
        }

        // The same version, sent as often as it takes, is the same request: the Mac keeps
        // it once however many of them arrive.
        let first = try wireID()
        XCTAssertEqual(first, item.id.uuidString)
        XCTAssertEqual(try wireID(), first)
        var planner = YapVisualUploadPlanner()
        XCTAssertEqual(planner.record(.transientFailure(reason: "http_503"), for: item, now: now), .stop)
        XCTAssertEqual(planner.record(.unreachable, for: item, now: now), .stop)
        XCTAssertEqual(try wireID(), first)
        XCTAssertEqual(
            try YapVisualMediaClient.httpRequest(token: "t", upload: YapMediaUploadRequest(moment: item, jpegData: bytes(8))).body,
            try YapVisualMediaClient.httpRequest(token: "t", upload: YapMediaUploadRequest(moment: item, jpegData: bytes(8))).body
        )

        store.markVisualMomentSynced(item, at: now)
        XCTAssertEqual(store.pendingVisualMoments(), [])

        // A caption added after the Mac saved it is a version the Mac has not seen. Under
        // the old id the Mac would answer "already saved" and keep the photo without it.
        let captioned = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.caption = "Budget slide" })
        let second = try wireID()
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(second, captioned.uploadId.uuidString)
        XCTAssertNotNil(UUID(uuidString: second))
        // The moment is still the same moment, and its photo the same file.
        XCTAssertEqual(captioned.id, item.id)
        XCTAssertEqual(captioned.imageFilename, item.imageFilename)
        let sent = YapMediaUploadRequest(moment: captioned, jpegData: bytes(8))
        XCTAssertEqual(sent.momentId, item.id.uuidString)
        XCTAssertEqual(sent.caption, "Budget slide")
        XCTAssertEqual(try wireID(), second)
        store.markVisualMomentSynced(captioned, at: now)

        // So is the cover switch, and so is text read off it later.
        let cover = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.useAsDayCover = true })
        let third = try wireID()
        XCTAssertEqual(Set([first, second, third]).count, 3)
        XCTAssertTrue(YapMediaUploadRequest(moment: cover, jpegData: bytes(8)).useAsDayCover)
        store.markVisualMomentSynced(cover, at: now)
        let read = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.ocrText = "Q3 targets\nQ4 targets" })
        XCTAssertEqual(Set([first, second, third, read.uploadId.uuidString]).count, 4)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])

        // A change that changes nothing, or one the Mac has no use for, keeps the id.
        store.markVisualMomentSynced(read, at: now)
        XCTAssertEqual(store.updateVisualMoment(id: item.id) { $0.caption = "Budget slide" }?.uploadId, read.uploadId)
        XCTAssertEqual(
            store.updateVisualMoment(id: item.id, keepsSyncState: true) { $0.dominantPalette = self.teal }?.uploadId,
            read.uploadId
        )
        XCTAssertEqual(store.pendingVisualMoments(), [])
    }

    func testAnEditWhileTheUploadIsUnderWayIsANewVersionToo() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.whiteboard)
        store.addVisualMoment(item, jpegData: bytes(8))
        // The first version is on its way when the text is read off the photo.
        let read = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.ocrText = "Launch plan" })
        XCTAssertNotEqual(read.uploadId, item.uploadId)

        // The Mac saved the version without the text. The one with it still has to go, and
        // under its own id it is taken.
        store.markVisualMomentSynced(item, receipt: YapMediaReceipt(attachedTo: "meeting"), at: now)
        let pending = try XCTUnwrap(store.pendingVisualMoments().first)
        XCTAssertEqual(pending.uploadId, read.uploadId)
        XCTAssertEqual(pending.macReceipt?.attachedTo, "meeting")
        XCTAssertNil(pending.syncedToMacAt)
    }

    func testAPhotoThatStopsBeingTheCoverIsSentAsANewVersion() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let first = moment(.ambientPhoto, minutesAgo: 30, cover: true)
        store.addVisualMoment(first, jpegData: bytes(8))
        store.markVisualMomentSynced(first, at: now)

        // A newer cover for the same day takes the switch away from the first.
        store.addVisualMoment(moment(.ambientPhoto, minutesAgo: 5, cover: true), jpegData: bytes(8))
        let demoted = try XCTUnwrap(store.loadVisualMoments().first { $0.id == first.id })
        XCTAssertFalse(demoted.useAsDayCover)
        XCTAssertNil(demoted.syncedToMacAt)
        XCTAssertNotEqual(demoted.uploadId, first.uploadId)
    }

    func testARecordFromBeforeVersionsGoesUnderItsOwnId() throws {
        let id = UUID()
        let old = """
        {"id":"\(id.uuidString)","capturedAt":"2027-01-15T07:55:00Z","kind":"slide","useAsDayCover":false}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(YapVisualMoment.self, from: Data(old.utf8))
        XCTAssertEqual(loaded.uploadId, id)
        XCTAssertNil(loaded.macReceipt)

        var changed = loaded
        changed.needsUploadAgain()
        changed.macReceipt = YapMediaReceipt(attachedTo: "meeting", sessionId: "s-1")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(YapVisualMoment.self, from: encoder.encode(changed)), changed)
        XCTAssertNotEqual(changed.uploadId, id)
        XCTAssertEqual(changed.id, id)
    }

    // MARK: - What the Mac Answers

    private let dayArtwork = String(repeating: "c4", count: 16)

    func testEverythingTheMacAnswersIsRead() throws {
        let sent = "0A1B2C3D-0000-4000-8000-00000000ABCD"
        let body = """
        {"id":"\(sent)","saved":true,"attachedTo":"dayCover","sessionId":"review-1",
         "artworkId":"\(dayArtwork)","artworkEtag":"e-42","dayCoverUpdated":true}
        """
        let decoded = try JSONDecoder().decode(YapMediaUploadResponse.self, from: Data(body.utf8))
        XCTAssertEqual(decoded, YapMediaUploadResponse(
            saved: true, id: sent, attachedTo: "dayCover", sessionId: "review-1",
            artworkId: dayArtwork, artworkEtag: "e-42", dayCoverUpdated: true
        ))
        XCTAssertTrue(decoded.answers(sent))

        let result = YapVisualMediaClient.result(for: json(body), sentID: sent)
        XCTAssertEqual(result.outcome, .saved)
        XCTAssertEqual(result.receipt, YapMediaReceipt(
            attachedTo: "dayCover", sessionId: "review-1", artworkId: dayArtwork, artworkEtag: "e-42",
            dayCoverUpdated: true
        ))
        XCTAssertEqual(result.receipt?.coverArtworkId, dayArtwork)

        // A photo the vault keeps out: `saved` false and the reason, with the id.
        let declined = #"{"id":"\#(sent)","saved":false,"reason":"vaultLocked","dayCoverUpdated":false}"#
        let locked = YapVisualMediaClient.result(for: json(declined), sentID: sent)
        XCTAssertEqual(locked.outcome, .vaultLocked)
        XCTAssertNil(locked.receipt)
        XCTAssertEqual(
            try JSONDecoder().decode(YapMediaUploadResponse.self, from: Data(declined.utf8)).reason, "vaultLocked"
        )

        // Saved with a meeting: no cover, so no artwork.
        let filed = YapVisualMediaClient.result(
            for: json(#"{"id":"\#(sent)","saved":true,"attachedTo":"meeting","sessionId":"m-7","dayCoverUpdated":false}"#),
            sentID: sent
        )
        XCTAssertEqual(filed.receipt, YapMediaReceipt(attachedTo: "meeting", sessionId: "m-7"))
        XCTAssertNil(filed.receipt?.coverArtworkId)

        // An artwork id or a validator that is not one is dropped, not kept.
        let odd = YapVisualMediaClient.result(
            for: json(#"{"id":"\#(sent)","saved":true,"artworkId":"../etc/passwd","artworkEtag":"a\"b","dayCoverUpdated":true}"#),
            sentID: sent
        )
        XCTAssertEqual(odd.outcome, .saved)
        XCTAssertNil(odd.receipt?.artworkId)
        XCTAssertNil(odd.receipt?.artworkEtag)
        XCTAssertEqual(odd.receipt?.dayCoverUpdated, false)
    }

    func testAnAnswerAboutAnotherPhotoIsNotThisOnes() async throws {
        let item = moment(.slide, ocr: "Roadmap")
        let upload = YapMediaUploadRequest(moment: item, jpegData: bytes(16))
        let other = UUID().uuidString
        XCTAssertEqual(
            YapVisualMediaClient.outcome(for: json(#"{"id":"\#(other)","saved":true}"#), sentID: upload.id),
            .transientFailure(reason: "idMismatch")
        )
        // The id reads the same in either case. An answer without one is nobody's.
        XCTAssertEqual(
            YapVisualMediaClient.outcome(for: json(#"{"id":"\#(upload.id.lowercased())","saved":true}"#), sentID: upload.id),
            .saved
        )
        XCTAssertEqual(
            YapVisualMediaClient.outcome(for: json(#"{"saved":true}"#), sentID: upload.id),
            .transientFailure(reason: "idMissing")
        )
        XCTAssertFalse(YapMediaUploadResponse(saved: true, id: other).answers(upload.id))
        XCTAssertFalse(YapMediaUploadResponse(saved: true).answers(upload.id))
        XCTAssertFalse(YapMediaUploadResponse(saved: true, id: "").answers(""))
        XCTAssertTrue(YapMediaUploadResponse(saved: true, id: "not-a-uuid").answers("not-a-uuid"))

        // Through the client: the wrong photo's answer does not mark this one as sent.
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let crossed = ScriptedTransport { _ in
            YapHTTPResponse(status: 200, body: Data(#"{"id":"\#(other)","saved":true}"#.utf8))
        }
        let wrong = await YapVisualMediaClient(transport: crossed).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(wrong.outcome, .transientFailure(reason: "idMismatch"))
        XCTAssertNil(wrong.receipt)
        XCTAssertEqual(wrong.reached, endpoint)

        let echoing = ScriptedTransport { _ in
            YapHTTPResponse(status: 200, body: Data(#"{"id":"\#(upload.id)","saved":true,"attachedTo":"ambient","dayCoverUpdated":false}"#.utf8))
        }
        let right = await YapVisualMediaClient(transport: echoing).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(right.outcome, .saved)
        XCTAssertEqual(right.receipt?.attachedTo, "ambient")
        XCTAssertEqual(right.reached, endpoint)
    }

    func testWhatTheMacDidWithAPhotoIsKeptWithIt() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.ambientPhoto, cover: true)
        store.addVisualMoment(item, jpegData: bytes(8))
        let receipt = YapMediaReceipt(
            attachedTo: "ambient", sessionId: "amb-3", artworkId: dayArtwork, artworkEtag: "e-1", dayCoverUpdated: true
        )
        store.markVisualMomentSynced(item, receipt: receipt, at: now)

        let saved = try XCTUnwrap(store.loadVisualMoments().first)
        XCTAssertEqual(saved.macReceipt, receipt)
        XCTAssertEqual(saved.syncedToMacAt, now)
        XCTAssertEqual(saved.uploadId, item.uploadId)

        // Taken off the cover again and sent as such: the Mac still has the cover it made.
        let plain = try XCTUnwrap(store.updateVisualMoment(id: item.id) { $0.useAsDayCover = false })
        store.markVisualMomentSynced(plain, receipt: YapMediaReceipt(attachedTo: "ambient", sessionId: "amb-3"), at: now)
        let after = try XCTUnwrap(store.loadVisualMoments().first)
        XCTAssertEqual(after.macReceipt?.coverArtworkId, dayArtwork)
        XCTAssertEqual(after.macReceipt?.artworkEtag, "e-1")
        XCTAssertNotNil(after.syncedToMacAt)

        // The next Mac has done nothing with it. The cover the last one made of a private
        // photo is still in the Vibes it sent, and stays hidden.
        store.resetVisualMomentSync()
        XCTAssertNil(store.loadVisualMoments().first?.macReceipt)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])
    }

    // MARK: - Failures That Pass and Failures That Do Not

    func testOnlyAPhotoTheMacCannotTakeIsGivenUpOn() {
        // The photo is at fault: sending it again changes nothing.
        for status in [400, 413, 415, 422] {
            XCTAssertEqual(
                YapVisualMediaClient.outcome(for: json(#"{"error":"no"}"#, status: status), sentID: sentID),
                .rejected(reason: "http_\(status)"), "\(status)"
            )
        }
        XCTAssertEqual(YapVisualMediaClient.permanentRefusals, [400, 413, 415, 422])

        // The Mac was busy, or something broke: worth another try.
        for status in [408, 425, 429, 500, 501, 502, 503, 504, 507, 599] {
            let outcome = YapVisualMediaClient.outcome(for: json("", status: status), sentID: sentID)
            XCTAssertEqual(outcome, .transientFailure(reason: "http_\(status)"), "\(status)")
            XCTAssertTrue(outcome.shouldRetry, "\(status)")
            XCTAssertNotEqual(outcome, .rejected(reason: "http_\(status)"), "\(status)")
        }
        // Whatever else a proxy in between comes up with is not the photo's fault either.
        for status in [409, 410, 418, 451] {
            XCTAssertEqual(
                YapVisualMediaClient.outcome(for: json("", status: status), sentID: sentID), .transientFailure(reason: "http_\(status)")
            )
        }
        // The Mac's own body for a 500.
        XCTAssertEqual(
            YapVisualMediaClient.outcome(for: json(#"{"error":"Could not save media"}"#, status: 500), sentID: sentID),
            .transientFailure(reason: "http_500")
        )
        XCTAssertFalse(YapMediaUploadOutcome.rejected(reason: "http_400").shouldRetry)
        XCTAssertEqual(YapMediaUploadOutcome.transientFailure(reason: "http_503").diagnosticName, "transient_failure")
    }

    func testABrokenConnectionIsTriedAgainNotGivenUpOn() async {
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let upload = YapMediaUploadRequest(moment: moment(), jpegData: bytes(8))

        let garbled = ScriptedTransport { _ in throw YapPeerSyncError.badResponse }
        let first = await YapVisualMediaClient(transport: garbled).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(first.outcome, .transientFailure(reason: "bad_response"))
        XCTAssertEqual(first.reached, endpoint)

        let cut = ScriptedTransport { _ in throw CancellationError() }
        let second = await YapVisualMediaClient(transport: cut).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(second.outcome, .transientFailure(reason: "cancelled"))

        struct Odd: Error {}
        let strange = ScriptedTransport { _ in throw Odd() }
        let third = await YapVisualMediaClient(transport: strange).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(third.outcome, .transientFailure(reason: nil))

        let busy = ScriptedTransport { _ in YapHTTPResponse(status: 503) }
        let fourth = await YapVisualMediaClient(transport: busy).upload(upload, candidates: [endpoint], token: "tok")
        XCTAssertEqual(fourth.outcome, .transientFailure(reason: "http_503"))
        XCTAssertTrue(fourth.outcome.shouldRetry)
    }

    func testAFailedPhotoIsTriedAgainFurtherApartAndOnlySoOften() {
        var planner = YapVisualUploadPlanner()
        let item = moment(.slide)
        XCTAssertEqual((1...5).map(YapVisualUploadPlanner.retryDelay(afterFailure:)), [4, 8, 16, 32, 64])
        XCTAssertEqual(YapVisualUploadPlanner.retryDelay(afterFailure: 0), 0)
        XCTAssertEqual(YapVisualUploadPlanner.retryDelay(afterFailure: 40), YapVisualUploadPlanner.retryMaxDelay)
        XCTAssertEqual(YapVisualUploadPlanner.maxRetries, 5)

        var clock = now
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [item])
        XCTAssertNil(planner.retryDelay(for: [item], privacyLockEnabled: false, now: clock))

        // Five retries, each after twice the wait of the one before.
        for (retry, wait) in [4.0, 8, 16, 32, 64].enumerated() {
            XCTAssertEqual(planner.record(.transientFailure(reason: "http_503"), for: item, now: clock), .stop)
            XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [], "retry \(retry + 1)")
            XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: clock), wait)
            XCTAssertEqual(
                planner.batch(from: [item], privacyLockEnabled: false, now: clock.addingTimeInterval(wait - 0.01)), []
            )
            clock = clock.addingTimeInterval(wait)
            XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [item])
        }
        // The fifth retry failed as well: that is the last one.
        planner.record(.transientFailure(reason: "http_503"), for: item, now: clock)
        clock = clock.addingTimeInterval(3_600)
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [])
        XCTAssertNil(planner.retryDelay(for: [item], privacyLockEnabled: false, now: clock))

        // Changed since, it is another version, and starts over.
        var edited = item
        edited.caption = "Now with a caption"
        edited.needsUploadAgain()
        XCTAssertEqual(planner.batch(from: [edited], privacyLockEnabled: false, now: clock), [edited])
        // And so does everything when Yap talks to another Mac.
        planner.reset()
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [item])
    }

    func testARetryThatWorksClearsTheSlate() {
        var planner = YapVisualUploadPlanner()
        let item = moment(.slide)
        planner.record(.transientFailure(reason: "http_502"), for: item, now: now)
        planner.record(.transientFailure(reason: "http_502"), for: item, now: now.addingTimeInterval(4))
        XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now.addingTimeInterval(4)), 8)

        XCTAssertEqual(planner.record(.saved, for: item, now: now.addingTimeInterval(12)), .carryOn)
        XCTAssertNil(planner.retryDelay(for: [], privacyLockEnabled: false, now: now.addingTimeInterval(12)))
        // Were it to fail again one day, it waits as a first failure does.
        planner.record(.transientFailure(reason: "http_502"), for: item, now: now.addingTimeInterval(60))
        XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now.addingTimeInterval(60)), 4)
    }

    func testARefusedPhotoIsNotOfferedAgainAndDoesNotHoldUpTheRest() {
        var planner = YapVisualUploadPlanner()
        let bad = moment(.slide, minutesAgo: 9)
        let good = moment(.whiteboard, minutesAgo: 3)
        XCTAssertEqual(planner.record(.rejected(reason: "http_413"), for: bad, now: now), .carryOn)
        XCTAssertEqual(planner.batch(from: [bad, good], privacyLockEnabled: false, now: now), [good])
        XCTAssertNil(planner.retryDelay(for: [bad], privacyLockEnabled: false, now: now))

        // One whose file is gone is not sent either.
        planner.markUnsendable(good)
        XCTAssertEqual(planner.batch(from: [bad, good], privacyLockEnabled: false, now: now.addingTimeInterval(86_400)), [])

        // One pass takes six; the rest follow.
        let many = (0..<9).map { moment(.ambientPhoto, minutesAgo: Double(20 - $0)) }
        XCTAssertEqual(YapVisualUploadPlanner().batch(from: many, privacyLockEnabled: false, now: now), Array(many.prefix(6)))
    }

    func testALockedVaultHoldsThePhotoAndAnOldMacMakesEverythingWait() {
        let item = moment()
        var vault = YapVisualUploadPlanner()
        // The photo the Mac said it about waits ten minutes. The pass goes on: the vault
        // does not hold everything (`YapBuild7IntegrationTests`).
        XCTAssertEqual(vault.record(.vaultLocked, for: item, now: now), .carryOn)
        XCTAssertNil(vault.pausedUntil)
        XCTAssertTrue(vault.isHeldByVault(item, now: now.addingTimeInterval(599)))
        XCTAssertEqual(vault.batch(from: [item], privacyLockEnabled: false, now: now.addingTimeInterval(599)), [])
        XCTAssertNil(vault.retryDelay(for: [item], privacyLockEnabled: false, now: now.addingTimeInterval(599)))
        XCTAssertEqual(vault.batch(from: [item], privacyLockEnabled: false, now: now.addingTimeInterval(601)), [item])

        var old = YapVisualUploadPlanner()
        XCTAssertEqual(old.record(.unsupported, for: item, now: now), .stop)
        XCTAssertEqual(old.batch(from: [item], privacyLockEnabled: false, now: now.addingTimeInterval(3_599)), [])
        XCTAssertEqual(old.batch(from: [item], privacyLockEnabled: false, now: now.addingTimeInterval(3_601)), [item])

        var unpaired = YapVisualUploadPlanner()
        XCTAssertEqual(unpaired.record(.unauthorized, for: item, now: now), .stop)
        XCTAssertNil(unpaired.retryDelay(for: [item], privacyLockEnabled: false, now: now))
    }

    func testAMacOutOfReachIsTriedAFewTimesThenLeftForTheNextSync() {
        var planner = YapVisualUploadPlanner()
        let item = moment()
        for wait in [4.0, 8, 16, 32, 64] {
            XCTAssertEqual(planner.record(.unreachable, for: item, now: now), .stop)
            XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now), wait)
            // The photo itself did nothing wrong: it is in the next pass.
            XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: now), [item])
        }
        planner.record(.unreachable, for: item, now: now)
        XCTAssertNil(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now))
        // Nothing left to send: nothing to wait for.
        XCTAssertNil(planner.retryDelay(for: [], privacyLockEnabled: false, now: now))

        // A sync went through, so the Mac is back.
        planner.macWasReached()
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: now), [item])
        planner.record(.unreachable, for: item, now: now)
        XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now), 4)
    }

    // MARK: - Privacy Lock: Nothing Leaves, Nothing Comes Back

    func testPrivacyLockKeepsEveryPhotoOnThisIPhone() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let board = moment(.whiteboard, minutesAgo: 8, ocr: "Layoff plan")
        let photo = moment(.ambientPhoto, minutesAgo: 4, caption: "Keep quiet")
        let cover = moment(.dayCover, minutesAgo: 2, cover: true)
        for item in [board, photo, cover] {
            store.addVisualMoment(item, jpegData: bytes(8))
        }
        let pending = store.pendingVisualMoments()
        XCTAssertEqual(pending.map(\.id), [board.id, photo.id, cover.id])

        var planner = YapVisualUploadPlanner()
        // Locked: not one of them is offered, and nothing counts down to trying.
        XCTAssertEqual(planner.batch(from: pending, privacyLockEnabled: true, now: now), [])
        XCTAssertNil(planner.retryDelay(for: pending, privacyLockEnabled: true, now: now))
        // That holds for one that was about to be tried again, too.
        planner.record(.transientFailure(reason: "http_503"), for: board, now: now)
        XCTAssertEqual(planner.batch(from: pending, privacyLockEnabled: true, now: now.addingTimeInterval(600)), [])
        XCTAssertNil(planner.retryDelay(for: pending, privacyLockEnabled: true, now: now.addingTimeInterval(1)))

        // They are still pending, untouched, and go once the lock is off.
        XCTAssertEqual(store.pendingVisualMoments(), pending)
        XCTAssertEqual(
            planner.batch(from: pending, privacyLockEnabled: false, now: now.addingTimeInterval(600)).map(\.id),
            [board.id, photo.id, cover.id]
        )
    }

    func testPrivacyLockHidesThePhotoHereAndTheMacsCopyOfIt() throws {
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let yesterday = YapVibesDates.dayKey(for: now.addingTimeInterval(-86_400), calendar: utc)
        let painted = String(repeating: "ab", count: 16)
        // The whiteboard went to the Mac before the lock was switched on. The Mac made it
        // that day's cover and names it in Vibes like any other artwork.
        var board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", caption: "Keep quiet", cover: true, palette: teal)
        board.syncedToMacAt = now
        board.macReceipt = YapMediaReceipt(
            attachedTo: "meeting", sessionId: "m-1", artworkId: dayArtwork, artworkEtag: "e-9", dayCoverUpdated: true
        )
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now),
            macName: "Studio",
            timeZone: "UTC",
            days: [
                YapVibesDay(
                    date: today, title: "Today", caption: "Keep quiet", chillScore: 60, turnCount: 9,
                    artworkId: dayArtwork, artworkEtag: "e-9", artworkSource: "home"
                ),
                YapVibesDay(
                    date: yesterday, title: "Yesterday", caption: "Painted by the Mac",
                    artworkId: painted, artworkEtag: "v1", artworkSource: "home"
                ),
            ]
        )

        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        let day = try XCTUnwrap(locked.days.first { $0.date == today })
        // Neither the photo on this iPhone nor the Mac's copy of it. With no `artworkId`
        // the views have no artwork to ask the cache or the Mac for.
        XCTAssertNil(day.localCoverFilename)
        XCTAssertNil(day.artworkId)
        XCTAssertNil(day.artworkEtag)
        XCTAssertNil(day.artworkSource)
        XCTAssertNil(day.caption)
        // The day is still there, with its numbers and the photo's colors.
        XCTAssertEqual(day.title, "Today")
        XCTAssertEqual(day.turnCount, 9)
        XCTAssertEqual(day.palette, teal)
        // A day the Mac painted itself is none of the lock's business.
        let other = try XCTUnwrap(locked.days.first { $0.date == yesterday })
        XCTAssertEqual(other.artworkId, painted)
        XCTAssertEqual(other.caption, "Painted by the Mac")
        XCTAssertFalse(locked.artworkToPrefetch().contains { $0.id == dayArtwork })

        // Unlocked, both are back.
        let open = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: false, now: now, calendar: utc
        )
        let shown = try XCTUnwrap(open.days.first { $0.date == today })
        XCTAssertEqual(shown.localCoverFilename, board.imageFilename)
        XCTAssertEqual(shown.artworkId, dayArtwork)
        XCTAssertEqual(shown.caption, "Keep quiet")
    }

    func testPrivacyLockHidesAnAmbientPhotoCoverAndKeepsAPlainCover() throws {
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let yesterday = YapVibesDates.dayKey(for: now.addingTimeInterval(-86_400), calendar: utc)
        func mac() -> YapVibesSnapshot {
            YapVibesSnapshot(
                generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
                days: [
                    YapVibesDay(date: today, title: "Today", artworkId: dayArtwork, artworkEtag: "e-1"),
                    YapVibesDay(date: yesterday, title: "Yesterday", artworkId: String(repeating: "d5", count: 16), artworkEtag: "d-1"),
                ]
            )
        }
        // An Ambient moment with nothing written in it is still a photo of where the user was.
        var ambient = moment(.ambientPhoto, minutesAgo: 30, cover: true, palette: teal)
        ambient.macReceipt = YapMediaReceipt(attachedTo: "ambient", artworkId: dayArtwork, dayCoverUpdated: true)
        XCTAssertFalse(ambient.showsWriting)
        XCTAssertTrue(ambient.isHiddenByPrivacyLock)
        // A picture taken to be the cover, with no words in it, is what a cover is for.
        var plain = moment(.dayCover, minutesAgo: 60 * 24, cover: true, palette: teal)
        plain.macReceipt = YapMediaReceipt(
            attachedTo: "dayCover", artworkId: String(repeating: "d5", count: 16), dayCoverUpdated: true
        )
        XCTAssertFalse(plain.isHiddenByPrivacyLock)
        // Unless the Mac filed it with an Ambient moment.
        var overheard = plain
        overheard.macReceipt?.attachedTo = "ambient"
        XCTAssertTrue(overheard.isHiddenByPrivacyLock)
        XCTAssertTrue(moment(.slide).isHiddenByPrivacyLock)
        XCTAssertTrue(moment(.dayCover, ocr: "Whiteboard behind the cake").isHiddenByPrivacyLock)

        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac(), turns: [], dictations: [], visualMoments: [ambient, plain],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        let hidden = try XCTUnwrap(locked.days.first { $0.date == today })
        XCTAssertNil(hidden.localCoverFilename)
        XCTAssertNil(hidden.artworkId)
        let kept = try XCTUnwrap(locked.days.first { $0.date == yesterday })
        XCTAssertEqual(kept.localCoverFilename, plain.imageFilename)
        XCTAssertNotNil(kept.artworkId)
    }

    func testAPhotoTheMacFiledWithAMeetingAndAmbientIsHiddenByPrivacyLock() throws {
        let sent = UUID().uuidString
        let body = """
        {"id":"\(sent)","saved":true,"attachedTo":"meeting","sessionId":"m-1","artworkId":"\(dayArtwork)",
         "artworkEtag":"e-1","dayCoverUpdated":true,"alsoAttachedToAmbient":true,"ambientSessionId":"amb-1"}
        """
        let answer = try JSONDecoder().decode(YapMediaUploadResponse.self, from: Data(body.utf8))
        XCTAssertEqual(answer.alsoAttachedToAmbient, true)
        XCTAssertEqual(answer.ambientSessionId, "amb-1")
        let receipt = try XCTUnwrap(answer.receipt)
        XCTAssertEqual(receipt, YapMediaReceipt(
            attachedTo: "meeting", sessionId: "m-1", artworkId: dayArtwork, artworkEtag: "e-1", dayCoverUpdated: true,
            alsoAttachedToAmbient: true, ambientSessionId: "amb-1"
        ))

        // Nothing written in it, and taken to be a cover: only the Mac knows that Ambient heard it.
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let photo = moment(.dayCover, minutesAgo: 10, cover: true, palette: teal)
        XCTAssertFalse(photo.isHiddenByPrivacyLock)
        store.addVisualMoment(photo, jpegData: bytes(8))
        store.markVisualMomentSynced(photo, receipt: receipt, at: now)
        let saved = try XCTUnwrap(store.loadVisualMoments().first)
        XCTAssertEqual(saved.macReceipt, receipt, "kept on disk with everything it says")
        XCTAssertTrue(saved.isFromAmbient)
        XCTAssertTrue(saved.isHiddenByPrivacyLock)
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])

        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        func snapshot(_ moments: [YapVisualMoment], locked: Bool) throws -> YapVibesDay {
            let mac = YapVibesSnapshot(
                generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
                days: [YapVibesDay(date: today, title: "Today", artworkId: dayArtwork, artworkEtag: "e-1")]
            )
            return try XCTUnwrap(YapLocalVibesBuilder.snapshot(
                mac: mac, turns: [], dictations: [], visualMoments: moments,
                privateCoverArtworkIDs: store.privateCoverArtworkIDs(),
                privacyLockEnabled: locked, now: now, calendar: utc
            ).days.first { $0.date == today })
        }
        let hidden = try snapshot([saved], locked: true)
        XCTAssertNil(hidden.localCoverFilename)
        XCTAssertNil(hidden.artworkId)
        XCTAssertNil(hidden.palette, "its colours are Ambient's")
        XCTAssertEqual(try snapshot([saved], locked: false).localCoverFilename, photo.imageFilename)

        // Deleted here, the Mac's copy stays hidden.
        store.deleteVisualMoment(id: photo.id)
        XCTAssertNil(try snapshot([], locked: true).artworkId)
    }

    func testAReceiptSaysItIsAmbientsByTheFlagOrTheSessionAndAnOldOneStillReads() throws {
        XCTAssertTrue(YapMediaReceipt(attachedTo: "ambient").belongsToAmbient)
        XCTAssertTrue(YapMediaReceipt(attachedTo: "meeting", alsoAttachedToAmbient: true).belongsToAmbient, "not named yet")
        XCTAssertTrue(YapMediaReceipt(attachedTo: "meeting", ambientSessionId: "amb-1").belongsToAmbient)
        XCTAssertFalse(YapMediaReceipt(attachedTo: "meeting", sessionId: "m-1").belongsToAmbient)
        XCTAssertFalse(YapMediaReceipt(attachedTo: "meeting", alsoAttachedToAmbient: false).belongsToAmbient)

        // As an earlier build kept it, and as it is written still for a photo that is not both's.
        let old = Data(#"{"attachedTo":"meeting","sessionId":"m-1","dayCoverUpdated":false}"#.utf8)
        let receipt = try JSONDecoder().decode(YapMediaReceipt.self, from: old)
        XCTAssertEqual(receipt, YapMediaReceipt(attachedTo: "meeting", sessionId: "m-1"))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["attachedTo", "sessionId", "dayCoverUpdated"])
        // One that cannot be read costs nothing else, and a session still says whose it is.
        let odd = try JSONDecoder().decode(
            YapMediaReceipt.self,
            from: Data(#"{"attachedTo":"meeting","alsoAttachedToAmbient":"yes","ambientSessionId":"amb-1"}"#.utf8)
        )
        XCTAssertNil(odd.alsoAttachedToAmbient)
        XCTAssertTrue(odd.belongsToAmbient)
    }

    func testAPrivateCoverNotYetAnsweredForIsHiddenOnTheMacsDayAsWell() throws {
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        // Sent, but the answer never arrived: there is no receipt naming the Mac's artwork.
        let board = moment(.whiteboard, minutesAgo: 10, ocr: "Reorg", cover: true)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
            days: [YapVibesDay(date: today, title: "Today", artworkId: dayArtwork, artworkEtag: "e-1")]
        )
        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertNil(locked.days.first?.artworkId)
        XCTAssertNil(locked.days.first?.localCoverFilename)
    }

    func testTheMacsCopyStaysHiddenAfterThePhotoIsDeletedHere() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", cover: true)
        store.addVisualMoment(board, jpegData: bytes(8))
        store.markVisualMomentSynced(
            board,
            receipt: YapMediaReceipt(attachedTo: "meeting", artworkId: dayArtwork, artworkEtag: "e-9", dayCoverUpdated: true),
            at: now
        )
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])

        // Deleted from this iPhone. The Mac still has its copy and still calls it the cover.
        store.deleteVisualMoment(id: board.id)
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])

        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
            days: [YapVibesDay(date: today, title: "Today", artworkId: dayArtwork, artworkEtag: "e-9")]
        )
        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [],
            privateCoverArtworkIDs: store.privateCoverArtworkIDs(),
            privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertNil(locked.days.first?.artworkId)
        // The list means nothing while the lock is off.
        let open = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [],
            privateCoverArtworkIDs: store.privateCoverArtworkIDs(),
            privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(open.days.first?.artworkId, dayArtwork)

        // Cleared and pruned photos are remembered the same way; a plain cover is not.
        let slide = moment(.slide, minutesAgo: 60 * 26, ocr: "Budget", cover: true)
        let view = moment(.dayCover, minutesAgo: 60 * 50, cover: true)
        let slideArt = String(repeating: "e6", count: 16)
        store.addVisualMoment(slide, jpegData: bytes(8))
        store.addVisualMoment(view, jpegData: bytes(8))
        store.markVisualMomentSynced(slide, receipt: YapMediaReceipt(artworkId: slideArt, dayCoverUpdated: true), at: now)
        store.markVisualMomentSynced(
            view, receipt: YapMediaReceipt(artworkId: String(repeating: "f7", count: 16), dayCoverUpdated: true), at: now
        )
        store.clearVisualMoments()
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork, slideArt])

        // A pairing that ended leaves that Mac's Vibes here, and with them what to hide.
        store.resetVisualMomentSync()
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork, slideArt])

        // Unpaired by the user, its Vibes are thrown away. Another Mac never had any of them.
        store.forgetMacVibes()
        XCTAssertEqual(store.privateCoverArtworkIDs(), [])
        XCTAssertEqual(store.privateCoverDays(), [])
    }

    // MARK: - A Private Cover Stays Hidden, Whatever Happens to the Photo

    /// Vibes as the Mac sends them, with one cover on each of `days`.
    private func macVibes(_ days: [(date: String, artwork: String)]) -> YapVibesSnapshot {
        YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now), macName: "Studio", timeZone: "UTC",
            days: days.map { YapVibesDay(date: $0.date, title: $0.date, caption: "On the board", artworkId: $0.artwork, artworkEtag: "e-1") }
        )
    }

    /// Vibes as the Vibes tab builds them: with everything the store says to hide.
    private func vibes(_ mac: YapVibesSnapshot, in store: YapSharedStore, locked: Bool) -> YapVibesSnapshot {
        YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: store.loadVisualMoments(),
            privateCoverArtworkIDs: locked ? store.privateCoverArtworkIDs() : [],
            privateCoverDays: locked ? store.privateCoverDays() : [],
            privacyLockEnabled: locked, now: now, calendar: utc
        )
    }

    func testAPrivateCoverDeletedWhileItIsOnItsWayStaysHiddenOnTheMacsDay() async throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let yesterday = YapVibesDates.dayKey(for: now.addingTimeInterval(-86_400), calendar: utc)
        let painted = String(repeating: "ab", count: 16)
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", caption: "Keep quiet", cover: true)
        let jpeg = bytes(8)
        store.addVisualMoment(board, jpegData: jpeg)
        // Nothing has been sent, so there is nothing of it on the Mac to hide.
        XCTAssertEqual(store.privateCoverDays(), [])

        // The photo reaches the Mac, which makes it the day's cover. It is deleted here
        // before the answer arrives, and the answer never does.
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let dayWasKnown = Counter()
        let lost = ScriptedTransport { [store] _ in
            // The day was written down before a byte left.
            if store.privateCoverDays().map(\.dateKey) == [today] { dayWasKnown.increment() }
            store.deleteVisualMoment(id: board.id)
            throw YapPeerSyncError.badResponse
        }
        let pending = try XCTUnwrap(store.pendingVisualMoments().first)
        let result = await YapVisualMediaClient(transport: lost)
            .upload(try store.mediaUploadRequest(for: pending, jpegData: jpeg), candidates: [endpoint], token: "tok")
        XCTAssertEqual(dayWasKnown.value, 1)
        XCTAssertEqual(lost.calls.count, 1)
        XCTAssertEqual(result.outcome, .transientFailure(reason: "bad_response"))
        var planner = YapVisualUploadPlanner()
        planner.settle(result, for: pending, startedUnder: planner.pairingGeneration, in: store, now: now)

        // No photo, no receipt, no artwork id. Only the day.
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(store.privateCoverArtworkIDs(), [])
        XCTAssertEqual(store.privateCoverDays(), [YapPrivateCoverDay(moment: board)])

        // The Mac shows its copy as today's cover, under an artwork id this iPhone was
        // never told. Locked, it is not shown; a day the Mac painted itself is.
        let mac = macVibes([(today, dayArtwork), (yesterday, painted)])
        let locked = vibes(mac, in: store, locked: true)
        let hidden = try XCTUnwrap(locked.days.first { $0.date == today })
        XCTAssertNil(hidden.artworkId)
        XCTAssertNil(hidden.artworkEtag)
        XCTAssertNil(hidden.caption)
        XCTAssertNil(hidden.localCoverFilename)
        XCTAssertFalse(locked.artworkToPrefetch().contains { $0.id == dayArtwork })
        XCTAssertEqual(locked.days.first { $0.date == yesterday }?.artworkId, painted)
        // The lock off, it is the Mac's cover like any other.
        XCTAssertEqual(vibes(mac, in: store, locked: false).days.first { $0.date == today }?.artworkId, dayArtwork)

        // It holds in a store opened later, by this process or the other one.
        let reopened = YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.visual.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
        XCTAssertEqual(reopened.privateCoverDays(), [YapPrivateCoverDay(moment: board)])
        XCTAssertNil(vibes(mac, in: reopened, locked: true).days.first { $0.date == today }?.artworkId)
    }

    func testAPrivateCoversDayIsKeptThroughEveryWayAPhotoCanGo() async throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        func day(_ daysAgo: Double) -> String {
            YapVibesDates.dayKey(for: now.addingTimeInterval(-daysAgo * 86_400), calendar: utc)
        }
        /// Sends `item` and loses the answer, as an upload called back does.
        func sendAndLoseTheAnswer(_ item: YapVisualMoment) async {
            store.addVisualMoment(item, jpegData: bytes(8))
            let cut = ScriptedTransport { _ in throw CancellationError() }
            let result = await YapVisualMediaClient(transport: cut)
                .upload(item, jpegData: bytes(8), from: store, to: UUID(), candidates: [endpoint], token: "tok")
            XCTAssertEqual(result.outcome, .transientFailure(reason: "cancelled"))
        }

        // A slide, an Ambient photo and a whiteboard, each sent as its day's cover with the
        // answer lost. Then one is deleted, one is pruned, and the rest are cleared.
        let slide = moment(.slide, minutesAgo: 10, ocr: "Budget", cover: true)
        let ambient = moment(.ambientPhoto, minutesAgo: 60 * 24 + 10, cover: true)
        let board = moment(.whiteboard, minutesAgo: 60 * 48 + 10, ocr: "Reorg", cover: true)
        for item in [slide, ambient, board] {
            await sendAndLoseTheAnswer(item)
        }
        XCTAssertEqual(Set(store.privateCoverDays().map(\.dateKey)), [day(0), day(1), day(2)])

        store.deleteVisualMoment(id: slide.id)
        XCTAssertEqual(store.pruneVisualMoments(maxCount: 1), [board.id])
        store.clearVisualMoments()
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(Set(store.privateCoverDays().map(\.dateKey)), [day(0), day(1), day(2)])
        // A pairing that ended does not forget them either.
        store.resetVisualMomentSync()
        XCTAssertEqual(Set(store.privateCoverDays().map(\.dateKey)), [day(0), day(1), day(2)])

        let mac = macVibes([(day(0), dayArtwork), (day(1), String(repeating: "d5", count: 16)), (day(2), String(repeating: "e6", count: 16))])
        XCTAssertEqual(vibes(mac, in: store, locked: true).days.compactMap(\.artworkId), [])
        XCTAssertEqual(vibes(mac, in: store, locked: false).days.compactMap(\.artworkId).count, 3)

        // What is not private, or not a cover, is not written down: a picture taken to be
        // the cover, and a whiteboard that is nobody's cover.
        let (other, cleanupOther) = makeStore()
        defer { cleanupOther() }
        let view = moment(.dayCover, minutesAgo: 5, cover: true)
        let notes = moment(.whiteboard, minutesAgo: 6, ocr: "Notes")
        XCTAssertFalse(view.isPrivateCoverOnMac)
        XCTAssertFalse(notes.isPrivateCoverOnMac)
        XCTAssertTrue(slide.isPrivateCoverOnMac)
        _ = try other.mediaUploadRequest(for: view, jpegData: bytes(8))
        _ = try other.mediaUploadRequest(for: notes, jpegData: bytes(8))
        XCTAssertEqual(other.privateCoverDays(), [])
        // The request is the one the client sends, unchanged.
        XCTAssertEqual(
            try other.mediaUploadRequest(for: slide, jpegData: bytes(8)), YapMediaUploadRequest(moment: slide, jpegData: bytes(8))
        )
        XCTAssertEqual(other.privateCoverDays(), [YapPrivateCoverDay(moment: slide)])
    }

    func testAnAnswerForADeletedPrivateCoverStillNamesWhatToHide() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let today = YapVibesDates.dayKey(for: now, calendar: utc)
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", cover: true)
        store.addVisualMoment(board, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: board, jpegData: bytes(8))
        store.deleteVisualMoment(id: board.id)

        // The answer arrives after all, for a photo that is gone: nothing to mark as sent,
        // and the artwork it names is kept.
        var planner = YapVisualUploadPlanner()
        let saved = YapMediaUploadResult(
            .saved, receipt: YapMediaReceipt(attachedTo: "meeting", artworkId: dayArtwork, artworkEtag: "e-9", dayCoverUpdated: true)
        )
        XCTAssertEqual(planner.settle(saved, for: board, startedUnder: planner.pairingGeneration, in: store, now: now), .carryOn)
        XCTAssertEqual(store.loadVisualMoments(), [])
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])
        XCTAssertEqual(store.privateCoverDays().map(\.dateKey), [today])

        // A plain cover the Mac filed with an Ambient moment is private too, once it says so.
        let view = moment(.dayCover, minutesAgo: 60 * 24, cover: true)
        let viewArt = String(repeating: "f7", count: 16)
        store.addVisualMoment(view, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: view, jpegData: bytes(8))
        XCTAssertEqual(store.privateCoverDays().map(\.dateKey), [today])
        store.markVisualMomentSynced(
            view, receipt: YapMediaReceipt(attachedTo: "ambient", artworkId: viewArt, dayCoverUpdated: true), at: now
        )
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork, viewArt])
        XCTAssertEqual(store.privateCoverDays().count, 2)
    }

    func testAPrivateCoversDayIsTheMacsDayAsWellAsThisIPhones() {
        // 23:30 on the 14th in Los Angeles is 07:30 on the 15th for a Mac counting in UTC.
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let late = YapVisualMoment(
            capturedAt: now.addingTimeInterval(-1_800), kind: .whiteboard, useAsDayCover: true, calendar: pacific
        )
        let day = YapPrivateCoverDay(moment: late)
        XCTAssertEqual(day.dateKey, "2027-01-14")
        XCTAssertEqual(day.dayKeys(calendar: utc), ["2027-01-14", "2027-01-15"])
        XCTAssertEqual(day.dayKeys(calendar: pacific), ["2027-01-14"])

        // A second private cover that day widens the entry; there is still one.
        let early = YapVisualMoment(
            capturedAt: now.addingTimeInterval(-20 * 3_600), kind: .slide, useAsDayCover: true, calendar: pacific
        )
        XCTAssertEqual(early.dateKey, "2027-01-14")
        let both = day.merged(with: YapPrivateCoverDay(moment: early))
        XCTAssertEqual(both.earliest, early.capturedAt)
        XCTAssertEqual(both.latest, late.capturedAt)
        XCTAssertEqual(both.dayKeys(calendar: utc), ["2027-01-14", "2027-01-15"])

        // It is written with its milliseconds and read back the same.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode([YapPrivateCoverDay].self, from: encoder.encode([both, day])), [both, day])
    }

    // MARK: - A Lost Pairing Is Not an Unpairing

    func testALostPairingKeepsWhatPrivacyLockHidesWhileTheMacsVibesAreStillHere() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        func day(_ daysAgo: Double) -> String {
            YapVibesDates.dayKey(for: now.addingTimeInterval(-daysAgo * 86_400), calendar: utc)
        }
        let slideArt = String(repeating: "d5", count: 16)
        let lostArt = String(repeating: "e6", count: 16)
        let painted = String(repeating: "ab", count: 16)

        // Today: a whiteboard the Mac made the cover of, which is not the cover any more.
        let board = moment(.whiteboard, minutesAgo: 20, ocr: "Layoff plan", cover: true)
        store.addVisualMoment(board, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: board, jpegData: bytes(8))
        store.markVisualMomentSynced(
            board, receipt: YapMediaReceipt(attachedTo: "meeting", artworkId: dayArtwork, dayCoverUpdated: true), at: now
        )
        let plain = try XCTUnwrap(store.updateVisualMoment(id: board.id) { $0.useAsDayCover = false })
        store.markVisualMomentSynced(plain, receipt: YapMediaReceipt(attachedTo: "meeting"), at: now)
        // Yesterday: a slide the Mac made the cover of, deleted here since.
        let slide = moment(.slide, minutesAgo: 60 * 24 + 5, ocr: "Budget", cover: true)
        store.addVisualMoment(slide, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: slide, jpegData: bytes(8))
        store.markVisualMomentSynced(slide, receipt: YapMediaReceipt(artworkId: slideArt, dayCoverUpdated: true), at: now)
        store.deleteVisualMoment(id: slide.id)
        // The day before: an Ambient photo sent as the cover and deleted before any answer.
        let ambient = moment(.ambientPhoto, minutesAgo: 60 * 48 + 5, cover: true)
        store.addVisualMoment(ambient, jpegData: bytes(8))
        _ = try store.mediaUploadRequest(for: ambient, jpegData: bytes(8))
        store.deleteVisualMoment(id: ambient.id)

        // The Vibes the Mac sent, kept for when it is out of reach.
        let mac = macVibes([(day(0), dayArtwork), (day(1), slideArt), (day(2), lostArt), (day(3), painted)])
        store.saveVibesSnapshot(mac)
        var state = store.loadSyncState()
        state.isPaired = true
        store.saveSyncState(state)
        XCTAssertEqual(vibes(mac, in: store, locked: true).days.compactMap(\.artworkId), [painted])

        // The Mac refuses the token. `markNeedsPairing` says so, and the photos are pending
        // again for whichever Mac is paired next. Nothing else happened.
        state.isPaired = false
        state.lastErrorMessage = "Your Mac no longer recognises this iPhone. Pair again."
        store.saveSyncState(state)
        store.resetVisualMomentSync()

        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [board.id])
        XCTAssertNil(store.loadVisualMoments().first?.macReceipt)
        // The Mac's Vibes are still here, and so is everything the lock hides in them.
        let cached = try XCTUnwrap(store.loadVibesSnapshot())
        XCTAssertEqual(cached, mac)
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork, slideArt])
        XCTAssertEqual(Set(store.privateCoverDays().map(\.dateKey)), [day(0), day(1), day(2)])
        let locked = vibes(cached, in: store, locked: true)
        XCTAssertEqual(locked.days.count, 4)
        XCTAssertEqual(locked.days.compactMap(\.artworkId), [painted])
        XCTAssertFalse(locked.artworkToPrefetch().contains { [dayArtwork, slideArt, lostArt].contains($0.id) })
        // As often as the pairing is lost.
        store.resetVisualMomentSync()
        XCTAssertEqual(vibes(cached, in: store, locked: true).days.compactMap(\.artworkId), [painted])

        // Unpaired by the user: the Vibes go, and only then what was known about them.
        store.forgetMacVibes()
        XCTAssertNil(store.loadVibesSnapshot())
        XCTAssertEqual(store.privateCoverArtworkIDs(), [])
        XCTAssertEqual(store.privateCoverDays(), [])
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [board.id])
    }

    func testOnlyUnpairingForgetsTheMacsVibesInTheApp() throws {
        // ios/YapCore/Tests/YapCoreTests/<this file> → ios/Yap/Services
        let services = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Yap/Services")
        func code(_ name: String) throws -> String {
            try String(contentsOf: services.appendingPathComponent(name), encoding: .utf8)
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }
        /// The body of the function declared with `signature`, up to the next declaration.
        func body(of signature: String, in source: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: signature))
            let rest = source[start.upperBound...]
            let end = rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }

        let manager = try code("YapSyncManager.swift")
        // One place forgets what Privacy Lock hides, and it is the one that throws the
        // Mac's Vibes and covers away for good: the user unpairing the Primary Sync Mac.
        XCTAssertEqual(manager.components(separatedBy: "store.forgetMacVibes()").count - 1, 1)
        let forget = try body(of: "private func forgetMacVibes(keepingPrivateCovers: Bool)", in: manager)
        XCTAssertTrue(forget.contains("store.forgetMacVibes()"))
        XCTAssertTrue(forget.contains("artwork.removeAll()"))
        // Kept, the Vibes go and nothing else of the store's does.
        let kept = try XCTUnwrap(forget.range(of: "if keepingPrivateCovers {"))
        let otherwise = try XCTUnwrap(forget.range(of: "} else {"))
        XCTAssertTrue(kept.upperBound < otherwise.lowerBound)
        XCTAssertEqual(
            forget[kept.upperBound..<otherwise.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines),
            "store.clearVibesSnapshot()"
        )
        // With several Macs the user unpairs one of them, and only the primary had Vibes.
        let unpair = try body(of: "func unpair(macID: UUID)", in: manager)
        XCTAssertTrue(unpair.contains("forgetMacVibes(keepingPrivateCovers: false)"))
        XCTAssertEqual(manager.components(separatedBy: "forgetMacVibes(keepingPrivateCovers: false)").count - 1, 1)
        // A refused token forgets the Mac and its Vibes, and nothing of what the lock
        // hides: pairing with that Mac again brings the same covers back.
        let lost = try body(of: "private func markNeedsPairing(_ message: String)", in: manager)
        XCTAssertTrue(lost.contains("next.isPaired = false"))
        XCTAssertTrue(lost.contains("forgetMacVibes(keepingPrivateCovers: true)"))
        for forgetting in ["keepingPrivateCovers: false", "store.forgetMacVibes", "resetVisualMomentSync", "forgettingPrivateCovers"] {
            XCTAssertFalse(lost.contains(forgetting), forgetting)
        }
        // So does another Mac being made the primary: the last one is still paired.
        let switched = try body(of: "func setPrimarySyncMac(_ macID: UUID)", in: manager)
        XCTAssertTrue(switched.contains("forgetMacVibes(keepingPrivateCovers: true)"))
        XCTAssertFalse(switched.contains("keepingPrivateCovers: false"))

        // The photos follow the pairing without forgetting what the lock hides, and every
        // photo is sent through the store, under the pairing its pass started with.
        let service = try code("YapVisualCaptureService.swift")
        XCTAssertTrue(service.contains("self.store.resetVisualMomentSync()"))
        XCTAssertFalse(service.contains("forgetMacVibes"))
        XCTAssertFalse(service.contains("forgettingPrivateCovers"))
        let sync = try code("YapVisualMediaSync.swift")
        // Through the client's own way in, which asks the store for the request and sends
        // nothing when a private cover's day could not be written down.
        XCTAssertTrue(sync.contains("client.upload(\n                moment,\n                jpegData: jpeg,\n                from: store,"))
        XCTAssertFalse(sync.contains("mediaUploadRequest"))
        XCTAssertFalse(sync.contains("YapMediaUploadRequest(moment:"))
        // To the Primary Sync Mac under its own token, and never the one token of an
        // older build read straight from the Keychain.
        XCTAssertTrue(sync.contains("primaryMacAccess("))
        XCTAssertFalse(sync.contains("tokens.loadToken"))
        XCTAssertTrue(service.contains("self.mediaSync.primaryMacChanged(from: previous, to: primary)"))
        XCTAssertFalse(service.contains(".map(\\.isPaired)"))
        XCTAssertTrue(sync.contains("planner.isCurrent(pairing)"))
        XCTAssertTrue(sync.contains("planner.settle(result, for: moment, startedUnder: pairing, in: store"))
        XCTAssertFalse(sync.contains("store.markVisualMomentSynced"))
    }

    // MARK: - A Refused Token Stops the Retries

    func testARefusedTokenAfterABusyMacDoesNotSendThePhotoOverAndOver() {
        var planner = YapVisualUploadPlanner()
        let item = moment(.slide)
        let other = moment(.whiteboard, minutesAgo: 3)

        // 503: tried again in four seconds.
        XCTAssertEqual(planner.record(.transientFailure(reason: "http_503"), for: item, now: now), .stop)
        XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: now), 4)
        var clock = now.addingTimeInterval(4)
        XCTAssertEqual(planner.batch(from: [item], privacyLockEnabled: false, now: clock), [item])

        // 401 on that retry. Its timer has run out, and stays run out.
        XCTAssertEqual(planner.record(.unauthorized, for: item, now: clock), .stop)
        XCTAssertTrue(planner.isSuspendedForAuth)
        for wait in [0, 0.5, 1, 4, 64, 3_600, 86_400] as [TimeInterval] {
            let later = clock.addingTimeInterval(wait)
            XCTAssertNil(planner.retryDelay(for: [item, other], privacyLockEnabled: false, now: later), "\(wait)")
            XCTAssertEqual(planner.batch(from: [item, other], privacyLockEnabled: false, now: later), [], "\(wait)")
        }

        // The loop `YapVisualMediaSync` runs, replayed from the start for a minute of a Mac
        // that answers 503 and then 401: a pass whenever the planner names a delay.
        var replay = YapVisualUploadPlanner()
        var answers: [YapMediaUploadOutcome] = [.transientFailure(reason: "http_503")]
        var passes = 0
        var delays: [TimeInterval] = []
        clock = now
        let end = now.addingTimeInterval(60)
        var due: Date? = now
        while let next = due, next <= end, passes < 1_000 {
            clock = next
            for photo in replay.batch(from: [item], privacyLockEnabled: false, now: clock) {
                passes += 1
                let answer = answers.isEmpty ? .unauthorized : answers.removeFirst()
                if replay.record(answer, for: photo, now: clock) == .stop { break }
            }
            let delay = replay.retryDelay(for: [item], privacyLockEnabled: false, now: clock)
            if let delay { delays.append(delay) }
            due = delay.map { clock.addingTimeInterval($0) }
        }
        // Sent twice: once into the 503, once into the 401. Never every half second.
        XCTAssertEqual(passes, 2)
        XCTAssertEqual(delays, [4])
        XCTAssertNil(due)

        // Paired again: the photo is due at once, and the count of its failures is kept.
        planner.resetAuthSuspension()
        XCTAssertFalse(planner.isSuspendedForAuth)
        XCTAssertEqual(planner.batch(from: [item, other], privacyLockEnabled: false, now: clock), [item, other])
        XCTAssertEqual(planner.record(.transientFailure(reason: "http_503"), for: item, now: clock), .stop)
        XCTAssertEqual(planner.retryDelay(for: [item], privacyLockEnabled: false, now: clock), 8)

        // A sync that went through says the same, and so does a new pairing.
        var synced = YapVisualUploadPlanner()
        synced.record(.unauthorized, for: item, now: now)
        XCTAssertEqual(synced.batch(from: [item], privacyLockEnabled: false, now: now), [])
        synced.macWasReached()
        XCTAssertEqual(synced.batch(from: [item], privacyLockEnabled: false, now: now), [item])
        var repaired = YapVisualUploadPlanner()
        repaired.record(.unauthorized, for: item, now: now)
        repaired.reset()
        XCTAssertFalse(repaired.isSuspendedForAuth)
        XCTAssertEqual(repaired.batch(from: [item], privacyLockEnabled: false, now: now), [item])
    }

    // MARK: - A `200` Has to Say All of It

    func testA200ThatDoesNotSayItAllIsTriedAgainNeverSavedNeverGivenUpOn() async throws {
        // The four answers that were read as "saved" or as "never send this again".
        XCTAssertEqual(outcome("{}"), .transientFailure(reason: "badResponse"))
        XCTAssertEqual(outcome(#"{"saved":false}"#), .transientFailure(reason: "notSaved"))
        XCTAssertEqual(outcome(#"{"id":123,"saved":true}"#), .transientFailure(reason: "idMissing"))
        XCTAssertEqual(outcome(#"{"saved":true}"#), .transientFailure(reason: "idMissing"))

        let other = "99999999-0000-4000-8000-000000000000"
        let malformed = [
            "{}",
            #"{"saved":false}"#,
            #"{"id":123,"saved":true}"#,
            #"{"saved":true}"#,
            // `saved` that is not `true` or `false`.
            #"{"id":"\#(sentID)","saved":"true"}"#,
            #"{"id":"\#(sentID)","saved":1}"#,
            #"{"id":"\#(sentID)","saved":null}"#,
            #"{"id":"\#(sentID)"}"#,
            // `id` that is not the string the photo was sent under.
            #"{"id":"","saved":true}"#,
            #"{"id":null,"saved":true}"#,
            #"{"id":["\#(sentID)"],"saved":true}"#,
            #"{"id":true,"saved":true}"#,
            #"{"id":"\#(other)","saved":true}"#,
            #"{"id":"\#(sentID)-","saved":true}"#,
            // Saved nothing, and not because of the vault.
            #"{"id":"\#(sentID)","saved":false}"#,
            #"{"id":"\#(sentID)","saved":false,"reason":"tooLarge"}"#,
            // Not an object, not JSON, nothing.
            "[]", "true", #""saved""#, "<html>", "",
        ]
        for body in malformed {
            let result = YapVisualMediaClient.result(for: json(body), sentID: sentID)
            guard case .transientFailure = result.outcome else {
                XCTFail("\(body) → \(result.outcome)")
                continue
            }
            XCTAssertFalse(result.outcome.didSave, body)
            XCTAssertTrue(result.outcome.shouldRetry, body)
            XCTAssertNil(result.receipt, body)
            // The same on any other 2xx.
            XCTAssertEqual(YapVisualMediaClient.outcome(for: json(body, status: 201), sentID: sentID), result.outcome, body)
        }
        // What the Mac does answer is still read as before.
        XCTAssertEqual(outcome(#"{"id":"\#(sentID)","saved":true,"dayCoverUpdated":false}"#), .saved)
        XCTAssertEqual(outcome(#"{"id":"\#(sentID)","saved":false,"reason":"vaultLocked","dayCoverUpdated":false}"#), .vaultLocked)
        XCTAssertEqual(outcome(#"{"saved":false,"reason":"vaultLocked"}"#), .vaultLocked)
        // And a status still gives a photo up.
        XCTAssertEqual(outcome(#"{"error":"Too large"}"#, status: 413), .rejected(reason: "http_413"))

        // Through the client, the store and the planner: the photo is not marked as sent,
        // is not refused, and is sent again when its wait is over.
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.slide, ocr: "Roadmap")
        store.addVisualMoment(item, jpegData: bytes(8))
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        var planner = YapVisualUploadPlanner()
        var clock = now
        for (index, body) in ["{}", #"{"saved":false}"#, #"{"id":123,"saved":true}"#, #"{"saved":true}"#].enumerated() {
            let transport = ScriptedTransport { _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
            let pending = try XCTUnwrap(planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: clock).first, body)
            let result = await YapVisualMediaClient(transport: transport)
                .upload(try store.mediaUploadRequest(for: pending, jpegData: bytes(8)), candidates: [endpoint], token: "tok")
            XCTAssertEqual(
                planner.settle(result, for: pending, startedUnder: planner.pairingGeneration, in: store, now: clock), .stop, body
            )
            XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id], body)
            XCTAssertNil(store.loadVisualMoments().first?.macReceipt, body)
            let wait = try XCTUnwrap(planner.retryDelay(for: store.pendingVisualMoments(), privacyLockEnabled: false, now: clock), body)
            XCTAssertEqual(wait, YapVisualUploadPlanner.retryDelay(afterFailure: index + 1), body)
            clock = clock.addingTimeInterval(wait)
        }
        // The Mac's real answer, when it comes, is taken.
        let pending = try XCTUnwrap(planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: clock).first)
        let answer = Data(#"{"id":"\#(pending.uploadId.uuidString)","saved":true,"attachedTo":"meeting","dayCoverUpdated":false}"#.utf8)
        let real = ScriptedTransport { _ in YapHTTPResponse(status: 200, body: answer) }
        let result = await YapVisualMediaClient(transport: real)
            .upload(try store.mediaUploadRequest(for: pending, jpegData: bytes(8)), candidates: [endpoint], token: "tok")
        XCTAssertEqual(planner.settle(result, for: pending, startedUnder: planner.pairingGeneration, in: store, now: clock), .carryOn)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        XCTAssertEqual(store.loadVisualMoments().first?.macReceipt?.attachedTo, "meeting")
    }

    // MARK: - The Cover Chosen Last Is the Mac's Cover

    /// The Mac's side of a day's cover (`PhoneSyncMedia.swift`): every upload under a new id
    /// is kept, and one that wants to be the cover becomes it, over whatever was. It goes
    /// by the kind and by the switch alike.
    private final class CoverKeepingMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [(id: String, kind: String, wantsDayCover: Bool)] = []
        private var currentCover: String?

        var uploads: [(id: String, kind: String, wantsDayCover: Bool)] {
            lock.lock()
            defer { lock.unlock() }
            return kept
        }

        /// The id the photo that is the cover now was sent under.
        var cover: String? {
            lock.lock()
            defer { lock.unlock() }
            return currentCover
        }

        private func keep(_ body: MacMediaRequest) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let wantsDayCover = body.kind == "dayCover" || body.useAsDayCover
            kept.append((body.id, body.kind, wantsDayCover))
            if wantsDayCover { currentCover = body.id }
            return wantsDayCover
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let body = try JSONDecoder().decode(MacMediaRequest.self, from: request.body)
            let becameCover = keep(body)
            let artwork = becameCover ? #","artworkId":"\#(String(repeating: "c4", count: 16))","artworkEtag":"e-1""# : ""
            return YapHTTPResponse(status: 200, body: Data(
                #"{"id":"\#(body.id)","saved":true,"attachedTo":"dayCover","dayCoverUpdated":\#(becameCover)\#(artwork)}"#.utf8
            ))
        }
    }

    /// Sends everything that is pending, as `YapVisualMediaSync` does, pass after pass.
    private func sendEverything(in store: YapSharedStore, to mac: YapSyncTransport) async {
        let endpoint = YapSyncEndpoint(host: "studio.local", port: 48_391)
        let client = YapVisualMediaClient(transport: mac)
        var planner = YapVisualUploadPlanner()
        for _ in 0..<8 {
            let batch = planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: now)
            guard !batch.isEmpty else { return }
            for moment in batch {
                // The way a pass sends it: through the store, which writes a private
                // cover's day down first.
                let result = await client.upload(
                    moment, jpegData: bytes(8), from: store, to: UUID(), candidates: [endpoint], token: "tok"
                )
                let step = planner.settle(result, for: moment, startedUnder: planner.pairingGeneration, in: store, now: now)
                if step != .carryOn { break }
            }
        }
    }

    func testAPhotoThatStoppedBeingTheCoverDoesNotTakeTheCoverBackOnTheMac() async throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = CoverKeepingMac()
        func stored(_ id: UUID) throws -> YapVisualMoment {
            try XCTUnwrap(store.loadVisualMoments().first { $0.id == id })
        }

        // A is taken as the day's cover and goes to the Mac. B is an older photo of that day.
        let b = moment(.ambientPhoto, minutesAgo: 60)
        let a = moment(.dayCover, minutesAgo: 5, cover: true)
        store.addVisualMoment(b, jpegData: bytes(8))
        store.addVisualMoment(a, jpegData: bytes(8))
        await sendEverything(in: store, to: mac)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        XCTAssertEqual(mac.cover, a.uploadId.uuidString)

        // B is chosen as the cover instead.
        store.updateVisualMoment(id: b.id) { $0.useAsDayCover = true }
        let demoted = try stored(a.id)
        let chosen = try stored(b.id)
        // A is a photo like any other now: not the cover by its switch, and not by its kind.
        XCTAssertEqual(demoted.kind, .ambientPhoto)
        XCTAssertFalse(demoted.useAsDayCover)
        XCTAssertFalse(demoted.becomesCoverOnMac)
        XCTAssertNotEqual(demoted.uploadId, a.uploadId)
        XCTAssertNil(demoted.syncedToMacAt)
        XCTAssertEqual(chosen.kind, .ambientPhoto)
        XCTAssertTrue(chosen.useAsDayCover)
        let request = YapMediaUploadRequest(moment: demoted, jpegData: bytes(8))
        XCTAssertEqual(request.kind, "ambientPhoto")
        XCTAssertFalse(request.useAsDayCover)
        // B was taken first, and still goes last: the cover goes after what is not one.
        XCTAssertLessThan(chosen.capturedAt, demoted.capturedAt)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [a.id, b.id])
        XCTAssertEqual(
            YapVisualUploadPlanner().batch(from: [chosen, demoted], privacyLockEnabled: false, now: now).map(\.id), [a.id, b.id]
        )

        await sendEverything(in: store, to: mac)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        // The Mac was sent A again and did not make it the cover. B is the cover.
        XCTAssertEqual(mac.uploads.map(\.id), [b.uploadId, a.uploadId, demoted.uploadId, chosen.uploadId].map(\.uuidString))
        XCTAssertEqual(mac.uploads.map(\.wantsDayCover), [false, true, false, true])
        XCTAssertEqual(mac.cover, chosen.uploadId.uuidString)
        XCTAssertEqual(try stored(b.id).macReceipt?.dayCoverUpdated, true)
        // On this iPhone too.
        let vibes = YapLocalVibesBuilder.applyingDayCovers(
            to: YapVibesSnapshot(generatedAt: YapVibesDates.iso(now), timeZone: "UTC"),
            moments: store.loadVisualMoments(), privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(vibes.days.first?.localCoverFilename, b.imageFilename)
    }

    func testACoverSwitchedOffIsNotSentAsACoverByItsKind() async throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = CoverKeepingMac()
        // A newer photo is the cover on the Mac, then the user takes a `.dayCover` and
        // switches it off again.
        let view = moment(.dayCover, minutesAgo: 5, cover: true)
        store.addVisualMoment(view, jpegData: bytes(8))
        await sendEverything(in: store, to: mac)
        let off = try XCTUnwrap(store.updateVisualMoment(id: view.id) { $0.useAsDayCover = false })
        // What comes back is what was stored.
        XCTAssertEqual(off, store.loadVisualMoments().first)
        XCTAssertEqual(off.kind, .ambientPhoto)
        XCTAssertFalse(off.becomesCoverOnMac)

        await sendEverything(in: store, to: mac)
        XCTAssertEqual(mac.uploads.map(\.wantsDayCover), [true, false])
        XCTAssertEqual(mac.uploads.last?.kind, "ambientPhoto")
        // Switched on again it is the cover, as the photo it now is.
        let on = try XCTUnwrap(store.updateVisualMoment(id: view.id) { $0.useAsDayCover = true })
        XCTAssertEqual(on.kind, .ambientPhoto)
        XCTAssertTrue(on.becomesCoverOnMac)

        // A record from before, a `.dayCover` with its switch off, is settled when the
        // day's covers are next gone through, and sent again as what it is.
        var old = moment(.dayCover, minutesAgo: 60 * 26)
        old.syncedToMacAt = now
        XCTAssertFalse(old.useAsDayCover)
        store.saveVisualMomentRecords(store.loadVisualMomentRecords() + [old])
        store.addVisualMoment(moment(.slide, minutesAgo: 1), jpegData: bytes(8))
        let settled = try XCTUnwrap(store.loadVisualMoments().first { $0.id == old.id })
        XCTAssertEqual(settled.kind, .ambientPhoto)
        XCTAssertNil(settled.syncedToMacAt)
        XCTAssertNotEqual(settled.uploadId, old.uploadId)
    }

    // MARK: - An Answer From a Mac That Is No Longer Paired

    func testAnAnswerFromAMacThatIsNoLongerPairedIsNotTakenIn() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = moment(.whiteboard, ocr: "Launch plan", cover: true)
        store.addVisualMoment(item, jpegData: bytes(8))
        var planner = YapVisualUploadPlanner()
        planner.record(.transientFailure(reason: "http_503"), for: item, now: now)

        // The photo is on its way when the Mac is unpaired.
        let pairing = planner.pairingGeneration
        XCTAssertTrue(planner.isCurrent(pairing))
        planner.reset()
        store.resetVisualMomentSync()
        XCTAssertFalse(planner.isCurrent(pairing))
        XCTAssertNotEqual(planner.pairingGeneration, pairing)

        // Its answer arrives late: saved, with a receipt.
        let late = YapMediaUploadResult(
            .saved, receipt: YapMediaReceipt(attachedTo: "meeting", artworkId: dayArtwork, dayCoverUpdated: true)
        )
        let untouched = planner
        XCTAssertNil(planner.settle(late, for: item, startedUnder: pairing, in: store, now: now))
        // Nothing of it is kept: the photo still has to go to the Mac that is paired next.
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [item.id])
        XCTAssertNil(store.loadVisualMoments().first?.macReceipt)
        XCTAssertNil(store.loadVisualMoments().first?.syncedToMacAt)
        XCTAssertEqual(planner, untouched)
        // Nor does a failure from that Mac count against the next one.
        for outcome in [YapMediaUploadOutcome.unauthorized, .vaultLocked, .unsupported, .rejected(reason: "http_413"), .unreachable] {
            XCTAssertNil(planner.settle(YapMediaUploadResult(outcome), for: item, startedUnder: pairing, in: store, now: now))
        }
        XCTAssertEqual(planner, untouched)
        XCTAssertFalse(planner.isSuspendedForAuth)
        XCTAssertNil(planner.pausedUntil)
        XCTAssertEqual(planner.batch(from: store.pendingVisualMoments(), privacyLockEnabled: false, now: now).map(\.id), [item.id])

        // Under the pairing there is now, the same answer is taken.
        let current = try XCTUnwrap(store.pendingVisualMoments().first)
        XCTAssertEqual(planner.settle(late, for: current, startedUnder: planner.pairingGeneration, in: store, now: now), .carryOn)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        XCTAssertEqual(store.loadVisualMoments().first?.macReceipt?.coverArtworkId, dayArtwork)
        // Only a reset moves on to the next pairing.
        let before = planner.pairingGeneration
        planner.record(.unauthorized, for: item, now: now)
        planner.resetAuthSuspension()
        planner.macWasReached()
        XCTAssertEqual(planner.pairingGeneration, before)
    }

    // MARK: - A Photo's Time, Saved and Read Back

    func testAPhotosTimeComesBackFromTheStoreToTheMillisecond() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        // 2027-01-15T07:55:00Z and 123.456 milliseconds: the camera does not wait for a second to end.
        let taken = Date(timeIntervalSince1970: 1_799_999_700.123456)
        let item = YapVisualMoment(capturedAt: taken, kind: .slide, ocrText: "Roadmap", calendar: utc)
        // A moment's time is whole milliseconds from the start.
        XCTAssertEqual(item.capturedAt, YapMediaTimestamp.rounded(taken))
        XCTAssertEqual(YapMediaTimestamp.milliseconds(from: item.capturedAt), 1_799_999_700_123)
        XCTAssertEqual(YapMediaTimestamp.string(from: item.capturedAt), "2027-01-15T07:55:00.123Z")

        store.addVisualMoment(item, jpegData: bytes(8))
        let loaded = try XCTUnwrap(store.loadVisualMoments().first)
        // The moment read back is the moment that was saved, to the last bit.
        XCTAssertEqual(loaded, item)
        XCTAssertEqual(loaded.capturedAt.timeIntervalSinceReferenceDate, item.capturedAt.timeIntervalSinceReferenceDate)
        XCTAssertEqual(YapMediaTimestamp.string(from: loaded.capturedAt), "2027-01-15T07:55:00.123Z")
        // So it is the same bytes on the wire before and after, and the same version.
        XCTAssertEqual(
            try YapVisualMediaClient.httpRequest(token: "t", upload: YapMediaUploadRequest(moment: loaded, jpegData: bytes(8))).body,
            try YapVisualMediaClient.httpRequest(token: "t", upload: YapMediaUploadRequest(moment: item, jpegData: bytes(8))).body
        )
        let onDisk = try String(
            contentsOf: store.containerURL.appendingPathComponent("yap.shared.visualMoments.v1.json"), encoding: .utf8
        )
        XCTAssertTrue(onDisk.contains(#""capturedAt" : "2027-01-15T07:55:00.123Z""#), onDisk)

        // The copy the camera handed back, never reloaded, marks the stored one as sent.
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000.987654)
        store.markVisualMomentSynced(item, at: sentAt)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        let synced = try XCTUnwrap(store.loadVisualMoments().first)
        XCTAssertEqual(synced.syncedToMacAt, YapMediaTimestamp.rounded(sentAt))
        XCTAssertEqual(YapMediaTimestamp.milliseconds(from: try XCTUnwrap(synced.syncedToMacAt)), 1_800_000_000_988)

        // The other process reads the same file and gets the same moment.
        let other = YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.visual.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
        XCTAssertEqual(other.loadVisualMoments(), [synced])
        // And saving what was read changes nothing, however often.
        var again = synced
        for _ in 0..<5 {
            other.saveVisualMomentRecords(other.loadVisualMomentRecords())
            again = try XCTUnwrap(other.loadVisualMoments().first)
        }
        XCTAssertEqual(again, synced)

        // Every millisecond is written and read back as itself, either side of 1970.
        for second in [0, 1, 59, 1_799_999_700, -1, -86_400] as [Int64] {
            for fraction in [0, 1, 7, 49, 99, 100, 123, 249, 250, 499, 500, 501, 750, 998, 999] as [Int64] {
                let milliseconds = second * 1000 + fraction
                let date = YapMediaTimestamp.date(milliseconds: milliseconds)
                let text = YapMediaTimestamp.string(from: date)
                XCTAssertTrue(text.hasSuffix(String(format: ".%03dZ", Int(fraction))), text)
                XCTAssertEqual(YapMediaTimestamp.date(from: text), date, text)
                XCTAssertEqual(YapMediaTimestamp.milliseconds(from: date), milliseconds, text)
                XCTAssertEqual(YapMediaTimestamp.rounded(date), date, text)
                // The Mac reads the same instant out of it.
                XCTAssertEqual(
                    MacMediaRequest.parseISO8601(text).map(YapMediaTimestamp.milliseconds(from:)), milliseconds, text
                )
            }
        }
        // Less than half a millisecond either way is the same millisecond.
        XCTAssertEqual(YapMediaTimestamp.string(from: Date(timeIntervalSince1970: 1_799_999_700.9996)), "2027-01-15T07:55:01.000Z")
        XCTAssertEqual(YapMediaTimestamp.string(from: Date(timeIntervalSince1970: 1_799_999_700.9994)), "2027-01-15T07:55:00.999Z")
        XCTAssertEqual(YapMediaTimestamp.string(from: Date(timeIntervalSince1970: -0.001)), "1969-12-31T23:59:59.999Z")

        // A record from before, written in whole seconds by the store's own encoder, and one
        // written as a number, are still read.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let id = UUID()
        let old = #"{"id":"\#(id.uuidString)","capturedAt":"2027-01-15T07:55:00Z","kind":"slide","syncedToMacAt":"2027-01-15T08:00:00Z"}"#
        let before = try decoder.decode(YapVisualMoment.self, from: Data(old.utf8))
        XCTAssertEqual(before.capturedAt, Date(timeIntervalSince1970: 1_799_999_700))
        XCTAssertEqual(before.syncedToMacAt, now)
        let numbered = #"{"id":"\#(id.uuidString)","capturedAt":821692500.25,"kind":"slide"}"#
        XCTAssertEqual(
            try JSONDecoder().decode(YapVisualMoment.self, from: Data(numbered.utf8)).capturedAt,
            Date(timeIntervalSinceReferenceDate: 821_692_500.25)
        )
        // Whatever the encoder does with a date, a moment writes its own times.
        for strategy in [JSONEncoder.DateEncodingStrategy.iso8601, .deferredToDate, .secondsSince1970] {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = strategy
            let data = try encoder.encode(synced)
            XCTAssertEqual(try decoder.decode(YapVisualMoment.self, from: data), synced)
            XCTAssertEqual(try JSONDecoder().decode(YapVisualMoment.self, from: data), synced)
        }
    }

    // MARK: - The Camera: Starting, and Not Starting

    func testACameraStoppedBeforePermissionIsGrantedDoesNotStart() {
        let lifecycle = YapCameraLifecycle()
        // The viewfinder comes up and iOS asks for the camera.
        let ticket = lifecycle.start()
        XCTAssertTrue(lifecycle.isCurrent(ticket))
        // The user swipes the camera away with the prompt still up.
        lifecycle.stop()
        XCTAssertFalse(lifecycle.isCurrent(ticket))
        // Then taps Allow. Nothing may start.
        XCTAssertEqual(lifecycle.afterPermission(granted: true, ticket: ticket), .ignore)
        XCTAssertEqual(lifecycle.afterPermission(granted: false, ticket: ticket), .ignore)
        XCTAssertFalse(lifecycle.isCurrent(ticket))
    }

    func testACameraStillOnScreenStartsWhenPermissionIsGranted() {
        let lifecycle = YapCameraLifecycle()
        let ticket = lifecycle.start()
        XCTAssertEqual(lifecycle.afterPermission(granted: true, ticket: ticket), .run)
        XCTAssertTrue(lifecycle.isCurrent(ticket))

        let refused = YapCameraLifecycle()
        let other = refused.start()
        XCTAssertEqual(refused.afterPermission(granted: false, ticket: other), .showDenied)
        // Nothing was ever started: nothing is current.
        XCTAssertFalse(YapCameraLifecycle().isCurrent(0))
        XCTAssertEqual(YapCameraLifecycle().afterPermission(granted: true, ticket: 0), .ignore)
    }

    func testAnAnswerForAnEarlierOpeningDoesNotStartTheCameraTwice() {
        let lifecycle = YapCameraLifecycle()
        let first = lifecycle.start()
        lifecycle.stop()
        // Opened again while the first prompt is still unanswered.
        let second = lifecycle.start()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(lifecycle.afterPermission(granted: true, ticket: first), .ignore)
        XCTAssertEqual(lifecycle.afterPermission(granted: true, ticket: second), .run)

        // Stopped while the session was being started: the start sees it afterwards.
        XCTAssertTrue(lifecycle.isCurrent(second))
        lifecycle.stop()
        XCTAssertFalse(lifecycle.isCurrent(second))
        // Stopping twice, or with nothing running, is harmless.
        lifecycle.stop()
        let third = lifecycle.start()
        XCTAssertTrue(lifecycle.isCurrent(third))
        XCTAssertFalse(lifecycle.isCurrent(second))
    }

    func testTheCameraLifecycleHoldsUpAcrossThreads() {
        let lifecycle = YapCameraLifecycle()
        let ran = Counter()
        // Many openings, each closed again before its permission answer arrives from
        // another queue.
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            let ticket = lifecycle.start()
            lifecycle.stop()
            if lifecycle.afterPermission(granted: true, ticket: ticket) == .run {
                ran.increment()
            }
        }
        XCTAssertEqual(ran.value, 0)
    }

    // MARK: - Opening the Camera From an Intent

    @MainActor
    func testARequestForTheCameraWaitsForTheApp() {
        let requests = YapCameraLaunchRequests()
        var opened = 0
        // The intent ran in a process that has not built its model yet.
        requests.open()
        requests.open()
        XCTAssertTrue(requests.hasPendingRequest)
        XCTAssertEqual(opened, 0)

        // The app is ready: the camera opens, once.
        requests.install { opened += 1 }
        XCTAssertEqual(opened, 1)
        XCTAssertFalse(requests.hasPendingRequest)

        // From then on at once.
        requests.open()
        XCTAssertEqual(opened, 2)
        XCTAssertFalse(requests.hasPendingRequest)
    }

    func testTheCaptureIntentCanBeCompiledIntoTheWidgetExtension() throws {
        // ios/YapCore/Tests/YapCoreTests/<this file> → ios/Shared/YapCameraCaptureIntent.swift
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = ios.appendingPathComponent("Shared/YapCameraCaptureIntent.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let imports = source.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("import ") || $0.hasPrefix("@preconcurrency import ") }
            .compactMap { $0.components(separatedBy: " ").last }
        XCTAssertEqual(Set(imports), ["AppIntents", "Foundation", "YapCore"])

        // Code only: the comments explain what the intent leaves to others.
        let code = source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        for appOnly in ["YapVisualCaptureService", "YapAppModel", "AVCapture", "VNRecognize", "MLModel", "UIApplication"] {
            XCTAssertFalse(code.contains(appOnly), "\(appOnly) is only in the app")
        }
        XCTAssertTrue(code.contains("struct YapCaptureVisualNoteIntent: AppIntent"))
        XCTAssertTrue(code.contains("YapCameraLaunchRequests.shared.open()"))

        // The control that runs it, in the widget extension next to the other two, and
        // the intent compiled into that target as well as into the app.
        let control = try String(
            contentsOf: ios.appendingPathComponent("YapLiveActivity/YapCameraControl.swift"), encoding: .utf8
        )
        XCTAssertTrue(control.contains("struct YapCameraControl: ControlWidget"))
        XCTAssertTrue(control.contains("ControlWidgetButton(action: YapCaptureVisualNoteIntent())"))
        XCTAssertTrue(control.contains(#"Label("Snap Whiteboard", systemImage: "camera.viewfinder")"#))
        XCTAssertTrue(control.contains(#".displayName("Snap Whiteboard")"#))
        XCTAssertEqual(YapControlKind.camera, "com.yap-dictate.ios.control.camera")
        XCTAssertEqual(Set([YapControlKind.camera, YapControlKind.dictate, YapControlKind.meeting]).count, 3)
        let bundle = try String(
            contentsOf: ios.appendingPathComponent("YapLiveActivity/YapLiveActivityWidget.swift"), encoding: .utf8
        )
        for registered in ["YapLiveActivityWidget()", "YapDictateControl()", "YapMeetingControl()", "YapCameraControl()"] {
            XCTAssertTrue(bundle.contains(registered), registered)
        }
        // What the control says is exported with the build, where a product or feature of
        // the platform may not be named (ITMS-90626).
        let words = control.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        for trademark in ["iPhone", "Siri", "Apple", "Dynamic Island", "Mac ", "Mac.", "Control Center", "Lock Screen"] {
            XCTAssertFalse(words.contains(trademark), trademark)
        }
        let project = try String(
            contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8
        )
        // The app, the widget extension and, since Build 9, the locked camera extension.
        XCTAssertEqual(project.components(separatedBy: "YapCameraCaptureIntent.swift in Sources */,").count - 1, 3)
        XCTAssertEqual(project.components(separatedBy: "YapCameraControl.swift in Sources */,").count - 1, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ios.appendingPathComponent("Yap/Intents/YapCameraCaptureIntent.swift").path))
    }

    // MARK: - Decoded Photos of Photos That Are Gone

    func testAPhotoThatIsPrunedOrDeletedIsNamedForForgetting() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let old = moment(.slide, minutesAgo: 90)
        let mid = moment(.slide, minutesAgo: 60)
        store.addVisualMoment(old, jpegData: bytes(8))
        store.addVisualMoment(mid, jpegData: bytes(8))
        let before = store.loadVisualMoments()

        // A third photo with room for two: the oldest is removed to make room.
        let new = moment(.slide, minutesAgo: 1)
        store.addVisualMoment(new, jpegData: bytes(8))
        XCTAssertEqual(store.pruneVisualMoments(keeping: new.id, maxCount: 2), [old.id])
        let afterPrune = store.loadVisualMoments()
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: before, in: afterPrune), [old.imageFilename])

        // One deleted by hand.
        store.deleteVisualMoment(id: mid.id)
        let afterDelete = store.loadVisualMoments()
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: afterPrune, in: afterDelete), [mid.imageFilename])

        // A photo that was only changed is still there, and one that was added is not gone.
        store.updateVisualMoment(id: new.id) { $0.caption = "Kept" }
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: afterDelete, in: store.loadVisualMoments()), [])
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: [], in: afterDelete), [])

        // Everything cleared.
        store.clearVisualMoments()
        XCTAssertEqual(YapVisualMoment.imageFilenames(removedFrom: afterDelete, in: store.loadVisualMoments()), [new.imageFilename])
    }
}

// MARK: - Test Doubles

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class MomentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var moments: [YapVisualMoment]

    init(_ moments: [YapVisualMoment]) {
        self.moments = moments
    }

    var value: [YapVisualMoment] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return moments
        }
        set {
            lock.lock()
            moments = newValue
            lock.unlock()
        }
    }
}
