import XCTest
@testable import YapCore

/// Which format the viewfinder runs in, how it slows down, and that the camera sets it up as that says.
/// Whether a sensor really gives 60 frames a second only an iPhone can show.
final class YapCameraViewfinderFormatTests: XCTestCase {
    private typealias Format = YapViewfinderFormat
    private typealias Size = YapViewfinderFormat.Size

    private static let full = Size(width: 4_032, height: 3_024)

    private func format(
        _ width: Int = 1_920, _ height: Int = 1_080, upTo rate: Double = 60, from slowest: Double = 1, photos: [Size] = [full],
        high: Bool = true, binned: Bool = false, view: Double = 106, zooms: Int = 0, colour: Format.Colour = .fullRange
    ) -> Format {
        Format(
            frame: Size(width: width, height: height), frameRates: [slowest...rate], photos: photos, hasHighPhotoQuality: high,
            isBinned: binned, fieldOfView: view, nativeZooms: zooms, colour: colour)
    }

    private func chosen(_ formats: Format...) -> Int? { YapViewfinderFormatPolicy.smoothFormat(in: formats) }

    // MARK: - Choosing

    func testTheViewfinderRunsAt60In1080p() {
        XCTAssertEqual(chosen(
            format(1_280, 720), format(upTo: 30), format(), format(3_840, 2_160, upTo: 30), format(3_840, 2_160, high: false)), 2)
        // Faster ones do 60 as well, and 59.94 is 60.
        XCTAssertEqual(chosen(format(upTo: 30), format(upTo: 240)), 1)
        XCTAssertEqual(chosen(format(upTo: 59.94)), 0)
        // The next larger one where 1080p does not.
        XCTAssertEqual(chosen(format(upTo: 30), format(3_840, 2_160)), 1)
        // One that only runs fast could not slow down in the dark.
        XCTAssertNil(chosen(format(upTo: 240, from: 60)))
    }

    func testPhotosAreNeverWorseForIt() {
        let small = [Size(width: 1_920, height: 1_080)]
        XCTAssertNil(chosen(format(photos: small), format(3_840, 2_160, upTo: 30)), "smaller")
        XCTAssertNil(chosen(format(high: false), format(3_840, 2_160, upTo: 30)), "plainer")
        XCTAssertEqual(chosen(format(photos: small), format(), format(3_840, 2_160, upTo: 30)), 1)
        // An iPhone from before there was a difference.
        XCTAssertEqual(chosen(format(high: false), format(3_840, 2_160, upTo: 30, high: false)), 0)
    }

    func testTheLensSeesAsMuchAsBefore() {
        XCTAssertNil(chosen(format(view: 80), format(3_840, 2_160, upTo: 30, view: 106)))
        XCTAssertEqual(chosen(format(view: 105.5), format(3_840, 2_160, upTo: 30, view: 106)), 0)
    }

    func testOnlyWidescreenInOrdinaryColour() {
        XCTAssertNil(chosen(format(1_920, 1_440)))
        XCTAssertNil(chosen(format(colour: .other)))
        XCTAssertEqual(chosen(format(colour: .other), format(colour: .videoRange), format(colour: .fullRange)), 2)
    }

    func testBetweenTwoThatDo() {
        XCTAssertEqual(chosen(format(), format(binned: true)), 1, "less heat")
        XCTAssertEqual(chosen(format(binned: true), format(zooms: 1)), 1, "2× has pixels of its own")
        XCTAssertEqual(chosen(format(), format()), 0, "the first")
    }

    func testWithoutOneTheCameraStaysAsItWas() {
        XCTAssertNil(chosen())
        XCTAssertNil(chosen(format(upTo: 30), format(3_840, 2_160, upTo: 30)))
        XCTAssertNil(chosen(format(1_280, 720)))
    }

    // MARK: - Photos and Pace

    func testThePhotoIsTheLargestYapHasAUseFor() {
        let huge = Size(width: 8_064, height: 6_048), small = Size(width: 1_920, height: 1_080)
        XCTAssertEqual(YapViewfinderFormatPolicy.photoSize(from: [small, Self.full, huge]), Self.full)
        XCTAssertEqual(YapViewfinderFormatPolicy.photoSize(from: [huge]), huge)
        XCTAssertNil(YapViewfinderFormatPolicy.photoSize(from: []))
    }

    func testItSlowsDownInTheDarkAndWithTheHeat() {
        XCTAssertEqual(YapViewfinderFormatPolicy.slowestRate(for: 60), 30)
        XCTAssertEqual(YapViewfinderFormatPolicy.slowestRate(for: 30), 30)
        XCTAssertEqual(YapViewfinderFormatPolicy.slowestRate(for: 24), 24)
        // Slightly warm is what any camera is after a while.
        XCTAssertNil(YapCameraResiliencePolicy.frameRateCap(for: .fair))
        // An effect in Control Center that only does 30.
        XCTAssertEqual(YapCameraResiliencePolicy.supportedFrameRate(60, ranges: [1...60], limits: [1...30]), 30)
    }

    func testAPageIsLookedForAFewTimesASecondAndSettlesWhenWarmToo() {
        for isWarm in [false, true] {
            let interval = isWarm ? YapViewfinderAnalysis.warmInterval : YapViewfinderAnalysis.interval
            XCTAssertTrue((2...4).contains(1 / interval))
            XCTAssertLessThan(interval, YapPageStability.graceTime)
            let page = YapPageQuad(
                topLeft: .init(x: 0.2, y: 0.2), topRight: .init(x: 0.8, y: 0.2), bottomRight: .init(x: 0.8, y: 0.8), bottomLeft: .init(x: 0.2, y: 0.8))
            var stability = YapPageStability(), last = 0.0, looks = 0
            for frame in 1...180 {
                let now = Double(frame) / 60
                guard YapViewfinderAnalysis.isDue(at: now, last: last, isWarm: isWarm) else { continue }
                last = now
                looks += 1
                stability.see(page, at: now)
            }
            XCTAssertLessThanOrEqual(looks, 12)
            XCTAssertNotNil(stability.stable, "warm: \(isWarm)")
        }
    }

    // MARK: - The Saved Lock

    /// The lock is asked for between two frames, so what the settings say is only worked out again when
    /// they are other bytes. A lock another process saves counts at once all the same.
    func testTheLockIsReadFromTheDiskEachTime() throws {
        let suite = "yap-viewfinder-lock-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let app = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let keyboard = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertFalse(app.isPrivacyLockConfirmedOff(), "nothing was saved")
        XCTAssertTrue(app.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let file = folder.appendingPathComponent("yap.shared.settings.v1.json")
        let open = try Data(contentsOf: file)
        for _ in 0..<3 {
            XCTAssertTrue(app.isPrivacyLockConfirmedOff())
            XCTAssertTrue(keyboard.saveSettings(YapSettings(privacyLockEnabled: true)))
            XCTAssertFalse(app.isPrivacyLockConfirmedOff())
            XCTAssertTrue(keyboard.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            XCTAssertTrue(app.isPrivacyLockConfirmedOff())
        }
        // As many bytes, and one of them another.
        var damaged = open
        damaged[damaged.startIndex] = UInt8(ascii: "[")
        try damaged.write(to: file)
        XCTAssertFalse(app.isPrivacyLockConfirmedOff())
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(app.isPrivacyLockConfirmedOff(), "gone is not off")
    }

    // MARK: - How It Is Wired

    func testTheCameraSetsUpWhatWasChosenBeforeItRuns() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let connect = try block("private func connect(_ device: AVCaptureDevice) -> State? {", in: camera)
        // With the input in, and in the same configuration: committed once.
        assertInOrder(["session.beginConfiguration()", "session.sessionPreset = .high", "session.addInput(newInput)", "session.addOutput(output)",
                       "applySmoothFormat(to: device) ?? applyVideoPreset()", "clips.attach("], in: connect)
        let smooth = try block("private func applySmoothFormat(to device: AVCaptureDevice) -> YapCameraReadout.VideoQuality? {", in: camera)
        assertInOrder(["YapViewfinderFormatPolicy.smoothFormat(in:", "device.lockForConfiguration()", "device.activeFormat = ", "setFrameRate("], in: smooth)
        XCTAssertFalse(smooth.contains("sessionPreset"), "a preset would take the format back")
        // Scan has the same camera in a format of its own.
        XCTAssertTrue(camera.contains("if !self.isConfigured || self.needsRebuild || self.hasLostFormat {"))
        XCTAssertTrue(camera.contains("if needsRebuild || !isConfigured || hasLostFormat {"))
        // Zoom, and with it every lens stop, is set for the format that was chosen.
        assertInOrder(["connect(device)", "Self.zoomSetup(for: device", "setZoom(zoom, on: device)", "settlePhotoSize(for: device)"],
                      in: try block("private func configure(position: AVCaptureDevice.Position) -> State? {", in: camera))
        // Nothing about the format gets past the lock: the session is asked for in two places, as before.
        assertInOrder(["self.configure(position:", "guard !self.isRefusedByPrivacyLock(ticket) else { return }", "self.session.startRunning()"],
                      in: try block("private func configureAndRun(_ ticket: Int) {", in: camera))
        XCTAssertEqual(camera.components(separatedBy: "session.startRunning()").count - 1, 2)
    }

    func testFramesAreNotHeldUpByWhatIsLookedForInThem() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        let frame = try block("    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {", in: camera)
        assertInOrder(["frames.pass(sampleBuffer)", "YapViewfinderAnalysis.isDue(", "return !isLooking", "looking.async {", "look(at: frame"], in: frame)
        XCTAssertFalse(frame.contains("YapPageVision"))
        XCTAssertTrue(camera.contains("DispatchQueue(label: \"com.yap-dictate.ios.camera.page\", qos: .utility)"))
        XCTAssertTrue(camera.contains("output.alwaysDiscardsLateVideoFrames = true"))
        assertInOrder(["guard !isPaused else { return }", "YapPageVision.page(inFrame: frame)", "guard !isPaused else { return }", "show(settled)"],
                      in: try block("    private func look(at frame: CVPixelBuffer, taken: TimeInterval) {", in: camera))
        // The smudge: the lock is read before the picture is made, and neither where the frames come.
        let lens = try code("Yap/Services/YapPhotoKeeperService.swift")
        assertInOrder(["guard isDue else { return }", "queue.async {", "self.picture(of: frame"], in: lens)
        assertInOrder(["!isPrivacyLocked()", "context.createCGImage("], in: try block("        private func picture(of frame: CMSampleBuffer", in: lens))
    }

    /// The zoom moves with every frame of a pinch, and a page with every look.
    func testWhatMovesAllTheTimeIsNotAnnouncedByTheCamera() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertFalse(camera.contains("@Published private(set) var currentRawZoom"))
        XCTAssertFalse(camera.contains("@Published private(set) var pageOutline"))
        let screen = String(camera[try XCTUnwrap(camera.range(of: "struct YapCameraCaptureView: View {")).lowerBound...])
        XCTAssertFalse(screen.contains("camera.currentRawZoom"))
        XCTAssertFalse(screen.contains("@ObservedObject private var meter"))
        // A deck that is left as it is has actions from before, which only know of the scene as it was then.
        XCTAssertTrue(screen.contains("actions: deckActions, scenePhase: scenePhase"))
        XCTAssertTrue(try code("Yap/Views/YapCameraDecks.swift").contains("one.state == other.state && one.scenePhase == other.scenePhase"))
    }

    // MARK: - Helpers

    private func code(_ path: String) throws -> String {
        let ios = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }

    /// From `opening` to the line that closes it, by its indentation.
    private func block(_ opening: String, in code: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        let line = code[..<start.upperBound].lastIndex(of: "\n").map(code.index(after:)) ?? code.startIndex
        let indent = code[line...].prefix { $0 == " " }
        let end = try XCTUnwrap(code.range(of: "\n\(indent)}", range: start.upperBound..<code.endIndex), opening)
        return String(code[start.lowerBound..<end.upperBound])
    }

    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("\(part) is missing, or comes too early", line: line)
            }
            from = found.upperBound
        }
    }
}
