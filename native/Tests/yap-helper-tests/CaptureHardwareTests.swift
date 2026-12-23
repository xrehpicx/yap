import AppKit
import CoreMedia
import CoreMIDI
import CryptoKit
import XCTest

@testable import yap_helper

/// Pack 2, Capture Hardware: slides, pedals and controllers, and whom a recording hears. No
/// device, no window and no sound of this Mac is used, but for CoreMIDI's own virtual port.
final class CaptureHardwareTests: XCTestCase {
    private var tmp: URL!
    private var slidesRoot: URL { tmp.appendingPathComponent("attachments", isDirectory: true) }
    private var meetingsRoot: URL { tmp.appendingPathComponent("Meetings", isDirectory: true) }

    override func setUpWithError() throws {
        let base = try XCTUnwrap(NoFollowFile.canonicalPath(FileManager.default.temporaryDirectory.path))
        tmp = URL(fileURLWithPath: base).appendingPathComponent("yap-hardware-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    // MARK: - Slides: what stands in for the Mac

    private final class FakeStream: SlideStream {
        var image: CGImage?
        private(set) var starts = 0
        private(set) var stops = 0
        private(set) var looks = 0
        private var onEnd: (() -> Void)?

        func start(onEnd: @escaping () -> Void) {
            starts += 1
            self.onEnd = onEnd
        }
        func stop() { stops += 1 }
        func frame() -> CGImage? {
            looks += 1
            return image
        }
        func closeWindow() { onEnd?() }
    }

    private final class FakeSource: SlideSource {
        let stream = FakeStream()
        var bundleID: String? = "com.apple.iWork.Keynote"
        var leftOut: [String] = []
        var opened = 0
        var closes = 0
        var then: (((window: SlideWindow, open: () -> SlideStream)?) -> Void)?

        func choose(leavingOut bundleIDs: [String], then: @escaping ((window: SlideWindow, open: () -> SlideStream)?) -> Void) {
            leftOut = bundleIDs
            self.then = then
        }
        func close() { closes += 1 }
        func pick() {
            then?((SlideWindow(bundleID: bundleID), { [self] in
                opened += 1
                return stream
            }))
        }
    }

    /// What Yap would answer, changed by a test as it goes.
    private final class World: @unchecked Sendable {
        var privacy = MacSystemPrivacy.open
        var epoch: UInt64 = 0
        var meeting: MeetingCaptureSignal.Live?
        var seconds = 12.5
        var excluded: [String] = []
        var isAsleep = false
        var text = "Q4 roadmap"
        var reads = 0
        var whileReading: () -> Void = {}
    }

    private func catcher(_ world: World, _ source: FakeSource) -> SlideCatcher {
        let catcher = SlideCatcher()
        catcher.looksByItself = false
        catcher.source = source
        catcher.environment = SlideEnvironment(
            pass: { MacPrivacyPass(privacy: { world.privacy }, epoch: { world.epoch }) },
            meeting: { world.meeting }, seconds: { world.seconds }, excludedApps: { world.excluded },
            isScreenAsleep: { world.isAsleep },
            read: { _ in
                world.reads += 1
                world.whileReading()
                return world.text
            }, root: slidesRoot)
        return catcher
    }

    private func meeting(_ id: String = "m-1") throws -> MeetingCaptureSignal.Live {
        let folder = meetingsRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return MeetingCaptureSignal.Live(id: id, directory: folder)
    }

    private func catching(_ world: World = World()) throws -> (SlideCatcher, FakeSource, World) {
        if world.meeting == nil { world.meeting = try meeting() }
        let source = FakeSource()
        let catcher = catcher(world, source)
        catcher.start()
        source.pick()
        XCTAssertEqual(catcher.phase, .catching)
        return (catcher, source, world)
    }

    /// A picture whose patches are set by `seed`; `speck` changes a few pixels only.
    private func picture(_ seed: UInt64, speck: Bool = false) throws -> CGImage {
        let size = 340
        let context = try XCTUnwrap(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var state = seed
        for y in 0..<10 {
            for x in 0..<10 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let grey = CGFloat(state >> 56) / 255
                context.setFillColor(CGColor(red: grey, green: grey, blue: grey, alpha: 1))
                context.fill(CGRect(x: x * 34, y: y * 34, width: 34, height: 34))
            }
        }
        if speck {
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 3, y: 3, width: 3, height: 3))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func onDisk() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: slidesRoot.path)) ?? []).sorted()
    }

    private func records() -> [AmbientLocalAttachmentRecord] { AmbientLocalAttachmentStore.records(in: slidesRoot) }

    /// Every byte under the folder of the test, to look for words in.
    private func everything() throws -> Data {
        var all = Data()
        for name in try FileManager.default.subpathsOfDirectory(atPath: tmp.path) {
            let url = tmp.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) { all.append(data) }
        }
        return all
    }

    // MARK: - Slides: which frames are kept

    func testASlideIsKeptOnceItHoldsAndSaysSomethingNew() throws {
        let (catcher, source, world) = try catching()
        source.stream.image = try picture(1)
        XCTAssertFalse(catcher.lookNow(), "seen once is not standing still")
        XCTAssertEqual(world.reads, 0)
        XCTAssertEqual(onDisk(), [])
        XCTAssertTrue(catcher.lookNow())
        let kept = try XCTUnwrap(records().first)
        XCTAssertEqual(kept.source, "slide")
        XCTAssertEqual(kept.meetingId, "m-1")
        XCTAssertEqual(kept.timestampSeconds, 12.5, "on the meeting's clock")
        XCTAssertEqual(kept.slideText, "Q4 roadmap")
        XCTAssertEqual(onDisk().count, 2, "a picture and its sidecar")

        // Another look with the same words, and then new words.
        source.stream.image = try picture(2)
        world.text = "  q4  ROADMAP."
        XCTAssertFalse(catcher.lookNow())
        XCTAssertFalse(catcher.lookNow())
        XCTAssertEqual(records().count, 1)
        source.stream.image = try picture(3)
        world.text = "Budget"
        XCTAssertFalse(catcher.lookNow())
        XCTAssertTrue(catcher.lookNow())
        XCTAssertEqual(records().count, 2)
    }

    /// Unchanged frames are not read and never reach the disk, not even for a moment.
    func testUnchangedFramesNeverTouchTheDisk() throws {
        let (catcher, source, world) = try catching()
        source.stream.image = try picture(1)
        _ = catcher.lookNow()
        XCTAssertTrue(catcher.lookNow())
        let before = onDisk()
        let folder = try FileManager.default.attributesOfItem(atPath: slidesRoot.path)[.modificationDate] as? Date
        for turn in 0..<30 {
            source.stream.image = try picture(1, speck: turn % 2 == 0)
            XCTAssertFalse(catcher.lookNow())
        }
        XCTAssertEqual(world.reads, 1)
        XCTAssertEqual(onDisk(), before)
        // Any file made in it and removed again would have moved this on.
        let after = try FileManager.default.attributesOfItem(atPath: slidesRoot.path)[.modificationDate] as? Date
        XCTAssertEqual(after, folder)
    }

    private func slide(_ title: String, _ lines: [String], dark: Bool, pointer: Bool = false, noisy: Bool = false) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let before = NSGraphicsContext.current
        defer { NSGraphicsContext.current = before }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (dark ? NSColor.black : NSColor.white).setFill()
        NSRect(x: 0, y: 0, width: 1920, height: 1080).fill()
        let ink: NSColor = dark ? .white : .black
        (title as NSString).draw(
            at: NSPoint(x: 120, y: 880), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 84), .foregroundColor: ink])
        for (index, line) in lines.enumerated() {
            (line as NSString).draw(
                at: NSPoint(x: 140, y: 720 - CGFloat(index) * 90),
                withAttributes: [.font: NSFont.systemFont(ofSize: 46), .foregroundColor: ink])
        }
        if pointer {
            NSColor.red.setFill()
            NSRect(x: 900, y: 300, width: 24, height: 36).fill()
        }
        let image = try XCTUnwrap(context.makeImage())
        guard noisy else { return image }
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.3]))
        return try XCTUnwrap(MediaImages.decode(data, maxPixels: 1920))
    }

    /// On slides as they are: thin writing on a plain ground.
    func testWritingMakesAnotherSlideAndAPointerDoesNot() throws {
        let title = "Q4 Roadmap", lines = ["Ship the phone app", "Hire two engineers", "Close the Berlin office"]
        for dark in [false, true] {
            let shown = try XCTUnwrap(SlideHash(slide(title, lines, dark: dark)))
            func distance(_ image: CGImage) throws -> Int { shown.distance(to: try XCTUnwrap(SlideHash(image))) }
            XCTAssertLessThanOrEqual(try distance(slide(title, lines, dark: dark, pointer: true)), SlideDetector.steady)
            XCTAssertLessThanOrEqual(try distance(slide(title, lines, dark: dark, noisy: true)), SlideDetector.steady)
            for other in [
                try slide(title, lines + ["Profit"], dark: dark), try slide("Budget", ["Revenue 4.2M"], dark: dark),
                try slide("Q3 Results", ["Sold the phone apps", "Lost two customers", "Opened the Paris office"], dark: dark),
            ] { XCTAssertGreaterThanOrEqual(try distance(other), SlideDetector.changed) }
        }
        XCTAssertGreaterThan(SlideDetector.changed, SlideDetector.steady)
    }

    func testAMovingPictureIsNeverKept() throws {
        let (catcher, source, world) = try catching()
        for seed in 1...8 {
            source.stream.image = try picture(UInt64(seed))
            XCTAssertFalse(catcher.lookNow())
        }
        XCTAssertEqual(world.reads, 0)
        XCTAssertEqual(onDisk(), [])
    }

    /// On its way to the store a frame is in memory only.
    func testNothingInTheCaptureWritesAFile() throws {
        for name in ["SlideCatcher", "SystemSlideSource", "SlideDetector"] {
            let text = try source("CaptureHardware/\(name).swift")
            for word in ["write(to", "FileManager", "temporaryDirectory", "FileHandle", "createFile", "CGImageDestination", "QuickCaptureScratch", "caches"] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
        let stream = try source("CaptureHardware/SystemSlideSource.swift")
        XCTAssertTrue(stream.contains("static let framesPerSecond: Int32 = 1"))
        XCTAssertTrue(stream.contains("configuration.allowedPickerModes = [.singleWindow]"))
        guard #available(macOS 14.0, *) else { return }
        let configuration = SystemSlideStream.configuration(content: CGSize(width: 1512, height: 850), scale: 2)
        XCTAssertEqual(configuration.minimumFrameInterval, CMTime(value: 1, timescale: 1))
        XCTAssertEqual(configuration.width, 1920)
        XCTAssertFalse(configuration.capturesAudio)
    }

    // MARK: - Slides: whom they are not taken of

    func testAnExcludedAppIsRefusedWhenItIsChosen() throws {
        for app in ["com.example.Bank", "com.example.bank.helper", "com.1password.1password", "com.yap-dictate.app", "", nil] as [String?] {
            let world = World()
            world.meeting = try meeting()
            world.excluded = ["com.example.bank"]
            let source = FakeSource()
            source.bundleID = app
            let catcher = catcher(world, source)
            catcher.start()
            XCTAssertTrue(source.leftOut.contains("com.example.bank"))
            XCTAssertTrue(source.leftOut.contains("com.1password.1password"))
            source.pick()
            XCTAssertEqual(catcher.phase, .off, app ?? "nil")
            XCTAssertEqual(catcher.lastEnd, .excludedApp, app ?? "nil")
            XCTAssertEqual(source.opened, 0, "no capture was even made")
            XCTAssertEqual(source.closes, 1)
        }
    }

    func testAnAppExcludedMeanwhileEndsTheCapture() throws {
        for looks in [true, false] {
            let (catcher, source, world) = try catching()
            source.stream.image = try picture(1)
            _ = catcher.lookNow()
            world.excluded = ["com.apple.iWork.Keynote"]
            // Noticed by the next look, and at once when Settings change.
            if looks { XCTAssertFalse(catcher.lookNow()) } else { catcher.conditionsChanged() }
            XCTAssertEqual(catcher.phase, .off)
            XCTAssertEqual(catcher.lastEnd, .excludedApp)
            XCTAssertEqual(source.stream.stops, 1)
            XCTAssertEqual(source.stream.looks, 1, "not looked at once more")
            XCTAssertEqual(onDisk(), [])
        }
    }

    // MARK: - Slides: when the capture ends

    func testTheCaptureItselfEndsOnEveryPauseStopAndLock() throws {
        let changes: [(String, SlideCatcher.End, (World) -> Void)] = [
            ("pause", .paused, { $0.meeting?.isPaused = true }),
            ("stop", .meetingOver, { $0.meeting = nil }),
            ("another meeting", .meetingOver, { $0.meeting?.id = "m-2" }),
            ("Privacy Mute", .locked, { $0.privacy.privacyLocked = true }),
            ("vault", .locked, { $0.privacy.vaultLocked = true }),
            ("screen lock", .locked, { $0.privacy.macLocked = true }),
            ("a lock that is over again, or a Forget", .locked, { $0.epoch += 1 }),
            ("screen sleep", .screenAsleep, { $0.isAsleep = true }),
        ]
        for (name, end, change) in changes {
            let (catcher, source, world) = try catching()
            source.stream.image = try picture(1)
            _ = catcher.lookNow()
            change(world)
            catcher.conditionsChanged()
            XCTAssertEqual(catcher.phase, .off, name)
            XCTAssertEqual(catcher.lastEnd, end, name)
            XCTAssertEqual(source.stream.stops, 1, name)
            XCTAssertEqual(source.closes, 1, name)
            XCTAssertFalse(catcher.lookNow(), name)
            XCTAssertEqual(onDisk(), [], name)
            // It stays off when things are as before.
            world.privacy = .open
            world.isAsleep = false
            catcher.conditionsChanged()
            XCTAssertEqual(source.stream.starts, 1, name)
        }
    }

    func testNothingBeginsWhileLockedPausedOrWithoutAMeeting() throws {
        let changes: [(World) -> Void] = [
            { $0.meeting = nil }, { $0.meeting?.isPaused = true }, { $0.privacy.vaultLocked = true },
            { $0.privacy.privacyLocked = true }, { $0.privacy.macLocked = true },
        ]
        for change in changes {
            let world = World()
            world.meeting = try meeting()
            change(world)
            let source = FakeSource()
            let catcher = catcher(world, source)
            catcher.start()
            XCTAssertEqual(catcher.phase, .off)
            XCTAssertNil(source.then, "not even asked for a window")
        }
        XCTAssertNil(SlideEnvironment().pass(), "closed until the app says otherwise")
    }

    /// A lock between choosing and the choice, a late choice, and a window that is closed.
    func testAChoiceIsOnlyUsedForWhatItWasMadeFor() throws {
        let world = World()
        world.meeting = try meeting()
        let source = FakeSource()
        let catcher = catcher(world, source)
        catcher.start()
        world.epoch += 1
        source.pick()
        XCTAssertEqual(catcher.lastEnd, .locked)
        XCTAssertEqual(source.opened, 0)

        catcher.start()
        let late = source.then
        catcher.stop(.asked)
        late?((SlideWindow(bundleID: "com.apple.iWork.Keynote"), { source.stream }))
        XCTAssertEqual(catcher.phase, .off)
        XCTAssertEqual(source.stream.starts, 0)

        catcher.start()
        source.pick()
        source.stream.closeWindow()
        XCTAssertEqual(catcher.lastEnd, .windowGone)
        XCTAssertEqual(source.stream.stops, 1)
    }

    /// A lock that comes on while a slide is being read keeps it from being written.
    func testALockWhileReadingKeepsTheSlideOffTheDisk() throws {
        let changes: [(World) -> Void] = [
            { $0.privacy.vaultLocked = true }, { $0.epoch += 1 }, { $0.meeting?.isPaused = true }, { $0.meeting = nil },
            { $0.excluded = ["com.apple.iWork.Keynote"] },
        ]
        for change in changes {
            let (catcher, source, world) = try catching()
            world.whileReading = { change(world) }
            source.stream.image = try picture(1)
            _ = catcher.lookNow()
            XCTAssertFalse(catcher.lookNow())
            XCTAssertEqual(world.reads, 1)
            XCTAssertEqual(onDisk(), [])
        }
    }

    /// The pack ends it from every place the app tells of, and the recorder tells of its own.
    func testThePackAndTheRecorderAreWiredToIt() throws {
        let pack = try source("CaptureHardware/CaptureHardwarePack.swift")
        for part in [
            "func privacyClosed() { slides.stop(.locked) }", "NSWorkspace.screensDidSleepNotification",
            "com.apple.screenIsLocked", "NSWorkspace.sessionDidResignActiveNotification",
        ] { XCTAssertTrue(pack.contains(part), part) }
        let recorder = try source("Meeting/MeetingRecorder.swift")
        XCTAssertTrue(recorder.contains("MeetingCaptureSignal.shared.setPaused(paused)"))
        XCTAssertTrue(recorder.contains("MeetingCaptureSignal.shared.ended()"))

        let signal = MeetingCaptureSignal()
        let told = Counter()
        signal.listen { told.add() }
        XCTAssertNil(signal.seconds)
        signal.began(id: "m", directory: tmp) { 4 }
        XCTAssertEqual(signal.seconds, 4)
        signal.setPaused(true)
        XCTAssertEqual(signal.live?.isPaused, true)
        signal.ended()
        XCTAssertNil(signal.live)
        XCTAssertNil(signal.seconds)
        XCTAssertEqual(told.count, 3)
    }

    // MARK: - Slides: at rest

    @discardableResult
    private func keep(_ text: String, in live: MeetingCaptureSignal.Live, at date: Date = Date(), allowed: () -> Bool = { true })
        throws -> AmbientLocalAttachment
    {
        let data = try XCTUnwrap(MediaImages.encode(picture(UInt64(text.count)), as: "jpg")).data
        return try AmbientLocalAttachmentStore.keepSlide(
            data, fileExtension: "jpg", text: text, meeting: live, seconds: 3, capturedAt: date, root: slidesRoot, allowed: allowed)
    }

    private func seal(_ live: MeetingCaptureSignal.Live) throws {
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: live.directory))
    }

    func testNothingReadableIsWrittenIntoASealedOrLockedSession() throws {
        let live = try meeting()
        XCTAssertThrowsError(try keep("secret", in: live, allowed: { false })) {
            XCTAssertEqual($0 as? AmbientLocalAttachmentError, .withheld)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: slidesRoot.path))
        // Locked while it was being written: it is taken back.
        var asked = 0
        XCTAssertThrowsError(try keep("secret", in: live, allowed: {
            asked += 1
            return asked == 1
        }))
        XCTAssertEqual(onDisk(), [])
        try seal(live)
        XCTAssertThrowsError(try keep("secret", in: live))
        XCTAssertEqual(onDisk(), [])
    }

    /// A slide from before its session was sealed: no picture and no word of it stays readable.
    func testSlidesOfASessionSealedLaterAreSealedToo() throws {
        let live = try meeting("sealed-1"), open = try meeting("open-1")
        let slide = try keep("Zanzibar merger", in: live)
        let other = try keep("Lunch menu", in: open)
        let plain = try Data(contentsOf: slide.fileURL)
        try seal(live)
        let backend = SoftwareVaultBackend()
        XCTAssertEqual(sweep(backend), .init(sealed: 1))

        XCTAssertFalse(FileManager.default.fileExists(atPath: slide.fileURL.path))
        let all = try everything()
        XCTAssertNil(all.range(of: Data("Zanzibar".utf8)))
        XCTAssertNil(all.range(of: plain))
        XCTAssertNotNil(all.range(of: Data("Lunch".utf8)), "the open meeting's is as it was")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.fileURL.path))

        let record = try XCTUnwrap(records().first { $0.meetingId == "sealed-1" })
        XCTAssertNil(record.slideText)
        XCTAssertEqual(AmbientLocalAttachmentStore.sessions(withSlidesSaying: ["zanzibar"], root: slidesRoot), [])
        // It is not lost: the key of this Mac opens it.
        let sealed = try XCTUnwrap(AmbientLocalAttachmentStore.attachment(record, root: slidesRoot).flatMap(MediaViewerItem.init))
        var environment = MediaMomentEnvironment()
        environment.backend = backend
        XCTAssertEqual(try MediaMomentStore.unlock(sealed, reason: "test", environment: environment).data, plain)
        // A second time there is nothing left to do.
        let before = onDisk()
        XCTAssertEqual(sweep(backend), .init())
        XCTAssertEqual(onDisk(), before)
    }

    private func sweep(_ backend: AmbientVaultKeyBackend) -> AmbientLocalAttachmentStore.SlideSweep {
        AmbientLocalAttachmentStore.sweepSealedSlides(root: slidesRoot, meetingsRoot: meetingsRoot, backend: backend)
    }

    private func sealSession(_ live: MeetingCaptureSignal.Live, _ backend: AmbientVaultKeyBackend) throws {
        try AmbientVault.sealSession(in: live.directory, backend: backend, forgettingVoices: false, slidesRoot: slidesRoot)
    }

    /// Sealing a session seals its slides before it returns.
    func testSealingASessionSealsItsSlidesWithIt() throws {
        let live = try meeting("sealed-1"), open = try meeting("open-1")
        try Data("the notes".utf8).write(to: live.directory.appendingPathComponent("notes.md"))
        let slide = try keep("Zanzibar merger", in: live), other = try keep("Lunch menu", in: open)
        try sealSession(live, SoftwareVaultBackend())
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: slide.fileURL.path))
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.fileURL.path))
    }

    /// A session is never sealed around a slide that is not, and nothing of it is lost for trying.
    func testASessionIsNotSealedWhileASlideCannotBe() throws {
        let live = try meeting("sealed-1")
        let notes = live.directory.appendingPathComponent("notes.md")
        try Data("the notes".utf8).write(to: notes)
        let slide = try keep("Zanzibar merger", in: live)
        // The lock cannot read the picture, so it cannot seal it.
        XCTAssertEqual(chmod(slide.fileURL.path, 0), 0)
        let backend = SoftwareVaultBackend()
        XCTAssertThrowsError(try sealSession(live, backend)) {
            XCTAssertEqual($0 as? AmbientLocalAttachmentError, .slideNotSealed)
        }
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: live.directory))
        XCTAssertEqual(try Data(contentsOf: notes), Data("the notes".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: live.directory.path).filter { $0.hasSuffix("yapenc") }, [])
        XCTAssertEqual(records().first?.slideText, "Zanzibar merger")
        // The same again once it can be.
        XCTAssertEqual(chmod(slide.fileURL.path, 0o600), 0)
        try sealSession(live, backend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)))
    }

    /// The lock itself does not tell when the readable copy stays behind.
    func testASessionIsNotSealedWhileTheReadableSlideWillNotGo() throws {
        let live = try meeting("sealed-1")
        let slide = try keep("Zanzibar merger", in: live)
        let sidecar = slidesRoot.appendingPathComponent("\(slide.id).meta.json")
        XCTAssertEqual(chflags(sidecar.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(sidecar.path, 0) }
        XCTAssertThrowsError(try sealSession(live, SoftwareVaultBackend()))
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: live.directory))
        // Sealed all the same, by an older Yap or a crash: it is counted, and told.
        try seal(live)
        let swept = sweep(NoSlideKey())
        XCTAssertEqual(swept.readable, 1)
        XCTAssertNotNil(CaptureHardwarePack.message(swept))
    }

    private func assertNotSealed(
        _ live: MeetingCaptureSignal.Live, _ why: String, line: UInt = #line
    ) {
        XCTAssertThrowsError(try sealSession(live, SoftwareVaultBackend()), why, line: line) {
            XCTAssertEqual($0 as? AmbientLocalAttachmentError, .slideNotSealed, why, line: line)
        }
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: live.directory), why, line: line)
    }

    /// Astra P1: a sidecar nobody can read says nothing of whose picture is beside it.
    func testASessionIsNotSealedBesideAPictureNobodyCanPlace() throws {
        let live = try meeting("sealed-1")
        let slide = try keep("Zanzibar merger", in: live)
        let picture = try Data(contentsOf: slide.fileURL)
        let sidecar = slidesRoot.appendingPathComponent("\(slide.id).meta.json")
        let told = try Data(contentsOf: sidecar)

        XCTAssertEqual(chmod(sidecar.path, 0), 0)
        assertNotSealed(live, "a sidecar that may not be read")
        XCTAssertEqual(chmod(sidecar.path, 0o600), 0)
        for (damaged, why) in [(Data("{".utf8), "cut short"), (Data(), "empty"), (Data(repeating: 0x20, count: 70_000), "too long")] {
            try damaged.write(to: sidecar)
            assertNotSealed(live, why)
        }
        try FileManager.default.removeItem(at: sidecar)
        assertNotSealed(live, "no sidecar at all")
        XCTAssertEqual(try Data(contentsOf: slide.fileURL), picture, "it may be anybody's, so it stays")

        // Told of under another extension, and a picture that is not even named by Yap.
        let text = try XCTUnwrap(String(data: told, encoding: .utf8))
        try Data(text.replacingOccurrences(of: #""fileExtension":"jpg""#, with: #""fileExtension":"png""#).utf8).write(to: sidecar)
        assertNotSealed(live, "a picture its sidecar does not tell of")
        try told.write(to: sidecar)
        let loose = slidesRoot.appendingPathComponent("copy of a slide.jpeg")
        try picture.write(to: loose)
        assertNotSealed(live, "a picture named for nothing")
        try FileManager.default.removeItem(at: loose)

        // What was never an attachment, and what can be placed elsewhere, is in nobody's way.
        try picture.write(to: slidesRoot.appendingPathComponent(".\(UUID().uuidString).partial"))
        try Data("x".utf8).write(to: slidesRoot.appendingPathComponent("notes.txt"))
        let other = try keep("Lunch menu", in: try meeting("open-1"))
        try sealSession(live, SoftwareVaultBackend())
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        let all = try everything()
        XCTAssertNil(all.range(of: Data("Zanzibar".utf8)))
        XCTAssertNil(all.range(of: picture))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.fileURL.path))
    }

    /// As the live recorder seals one.
    private func sealEpisode(_ live: MeetingCaptureSignal.Live) throws {
        try AmbientVault.sealSession(
            in: live.directory, backend: SoftwareVaultBackend(), forgettingVoices: false, slidesRoot: slidesRoot,
            cannotOwnSlides: true)
    }

    private func assertEpisodeNotSealed(
        _ live: MeetingCaptureSignal.Live, _ why: String, line: UInt = #line
    ) {
        XCTAssertThrowsError(try sealEpisode(live), why, line: line) {
            XCTAssertEqual($0 as? AmbientLocalAttachmentError, .slideNotSealed, why, line: line)
        }
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: live.directory), why, line: line)
    }

    /// Astra P1: a sidecar that does not fit its picture still says whose it is.
    func testAnEpisodeIsNotSealedBesideAMisfitSlideThatNamesIt() throws {
        let own = try meeting("episode-1"), other = try meeting("episode-2")
        let slide = try keep("Zanzibar merger", in: own)
        let sidecar = slidesRoot.appendingPathComponent("\(slide.id).meta.json")
        let told = try XCTUnwrap(String(data: Data(contentsOf: sidecar), encoding: .utf8))
        func tell(_ old: String, _ new: String) throws {
            XCTAssertTrue(told.contains(old), old)
            try Data(told.replacingOccurrences(of: old, with: new).utf8).write(to: sidecar)
        }
        let misfits: [(old: String, new: String, why: String)] = [
            (#""fileExtension":"jpg""#, #""fileExtension":"png""#, "another picture type"),
            (#""fileExtension":"jpg""#, #""fileExtension":"../x""#, "no picture type at all"),
            (#""fileExtension":"jpg""#, #""was":"jpg""#, "no picture type told"),
            (slide.id, UUID().uuidString.lowercased(), "another picture's name"),
        ]
        for misfit in misfits {
            try tell(misfit.old, misfit.new)
            assertEpisodeNotSealed(own, misfit.why)
            XCTAssertTrue(FileManager.default.fileExists(atPath: slide.fileURL.path), misfit.why)
        }
        // Named as a session and not as a meeting, which is the same to it.
        let misfit = told.replacingOccurrences(of: #""fileExtension":"jpg""#, with: #""fileExtension":"png""#)
        try Data(misfit.replacingOccurrences(of: #""meetingId""#, with: #""sessionId""#).utf8).write(to: sidecar)
        assertEpisodeNotSealed(own, "named as a session")
        // It names one recording, and is in no other's way.
        try tell(#""fileExtension":"jpg""#, #""fileExtension":"png""#)
        try sealEpisode(other)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: other.directory))
        // Told right again, it is sealed with its own.
        try Data(told.utf8).write(to: sidecar)
        try sealEpisode(own)
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)))
    }

    /// Astra P1: nobody can say what is in a folder that cannot be listed, whoever asks.
    func testAnEpisodeIsNotSealedWhenTheSlidesCannotBeListed() throws {
        let live = try meeting("episode-1")
        try keep("Zanzibar merger", in: try meeting("open-1"))
        XCTAssertEqual(chmod(slidesRoot.path, 0o300), 0)
        defer { chmod(slidesRoot.path, 0o700) }
        assertEpisodeNotSealed(live, "a folder that cannot be listed")
        XCTAssertEqual(chmod(slidesRoot.path, 0o700), 0)
        try sealEpisode(live)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        // No slide was ever caught: no folder, and nothing in the way.
        try FileManager.default.removeItem(at: slidesRoot)
        try sealEpisode(try meeting("episode-2"))
    }

    /// The recorder deletes an episode it cannot seal, and an episode has no slides: somebody else's
    /// stray picture must not cost one. A slide that is known to be its own still stops it.
    func testALiveEpisodeIsNotLostToSomebodyElsesPicture() throws {
        let live = try meeting("episode-1"), own = try meeting("episode-2")
        let slide = try keep("Zanzibar merger", in: own)
        let stray = slidesRoot.appendingPathComponent("\(UUID().uuidString).jpg")
        try Data("x".utf8).write(to: stray)
        assertNotSealed(live, "whoever could own it is not sealed")
        try sealEpisode(live)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertEqual(chmod(slide.fileURL.path, 0), 0)
        XCTAssertThrowsError(try sealEpisode(own))
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: own.directory))

        // Only the live recorder says so, and only a meeting is told to the catcher.
        let sources = "Meeting/"
        XCTAssertTrue(try source(sources + "AmbientRecordingController.swift").contains("cannotOwnSlides: true"))
        XCTAssertFalse(try source(sources + "AmbientRecordingController.swift").contains("MeetingCaptureSignal.shared"))
        XCTAssertFalse(try source(sources + "AmbientTimelineView.swift").contains("cannotOwnSlides"))
    }

    func testASessionIsNotSealedWhenTheSlidesCannotBeListed() throws {
        let live = try meeting("sealed-1")
        try keep("Zanzibar merger", in: live)
        XCTAssertEqual(chmod(slidesRoot.path, 0o300), 0)
        defer { chmod(slidesRoot.path, 0o700) }
        assertNotSealed(live, "a folder that cannot be listed")
        XCTAssertEqual(sweep(SoftwareVaultBackend()), .init(), "nothing is sealed, so there is nothing to tell")
        try seal(live)
        let swept = sweep(SoftwareVaultBackend())
        XCTAssertEqual(swept, .init(isUnread: true))
        XCTAssertNotNil(CaptureHardwarePack.message(swept))
        XCTAssertEqual(chmod(slidesRoot.path, 0o700), 0)
        XCTAssertEqual(sweep(SoftwareVaultBackend()), .init(sealed: 1))
        // No slide was ever caught: no folder, and nothing in the way.
        try FileManager.default.removeItem(at: slidesRoot)
        try sealSession(try meeting("sealed-2"), SoftwareVaultBackend())
    }

    /// At launch the same is told and not passed over, and not deleted: it may be an open meeting's.
    func testTheSweepTellsOfPicturesNobodyCanPlace() throws {
        let live = try meeting("sealed-1")
        let slide = try keep("Zanzibar merger", in: live)
        try Data("{".utf8).write(to: slidesRoot.appendingPathComponent("\(slide.id).meta.json"))
        XCTAssertEqual(sweep(SoftwareVaultBackend()), .init())
        try seal(live)
        for _ in 0..<2 {
            let swept = sweep(SoftwareVaultBackend())
            XCTAssertEqual(swept, .init(unplaced: 1))
            XCTAssertNotNil(CaptureHardwarePack.message(swept))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: slide.fileURL.path))
    }

    /// Astra P1: a picture that will not go keeps its sidecar, so trying again finds it again.
    func testAPictureThatWillNotGoStopsEveryTry() throws {
        let live = try meeting("sealed-1")
        let slide = try keep("Zanzibar merger", in: live)
        let picture = try Data(contentsOf: slide.fileURL)
        let sidecar = slidesRoot.appendingPathComponent("\(slide.id).meta.json")
        XCTAssertEqual(chflags(slide.fileURL.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(slide.fileURL.path, 0) }
        for _ in 0..<3 {
            assertNotSealed(live, "the picture is still there")
            XCTAssertEqual(try Data(contentsOf: slide.fileURL), picture)
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path), "it still says whose it is")
            XCTAssertEqual(records().count, 2, "one sealed copy, however often it is tried")
        }
        XCTAssertFalse(AmbientLocalAttachmentStore.remove(id: slide.id, root: slidesRoot))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))

        // The same at launch, with a key and without one.
        try seal(live)
        XCTAssertEqual(sweep(SoftwareVaultBackend()), .init(readable: 1))
        XCTAssertEqual(sweep(NoSlideKey()), .init(readable: 1))
        try FileManager.default.removeItem(at: AmbientVault.envelopeURL(in: live.directory))

        // An older Yap took the sidecar and left the picture.
        try FileManager.default.removeItem(at: sidecar)
        assertNotSealed(live, "only the picture is left")
        XCTAssertEqual(chflags(slide.fileURL.path, 0), 0)
        try sealSession(live, SoftwareVaultBackend())
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: live.directory))
        let all = try everything()
        XCTAssertNil(all.range(of: picture))
        XCTAssertNil(all.range(of: Data("Zanzibar".utf8)))
        XCTAssertEqual(records().count, 1)
    }

    /// Being marked as locked is not enough: the picture must be the drawn one.
    func testALockedSlideThatStillShowsItsPictureStopsTheSealing() throws {
        let live = try meeting("sealed-1")
        let slide = try keep("Zanzibar merger", in: live)
        let vault = slidesRoot.appendingPathComponent(".\(slide.id).vault.json")
        try Data("{}".utf8).write(to: vault)
        assertNotSealed(live, "a lock nobody can read, beside the picture")
        try FileManager.default.removeItem(at: vault)
        try sealSession(live, SoftwareVaultBackend())
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)))
    }

    private struct NoSlideKey: AmbientVaultKeyBackend {
        var isHardwareBacked: Bool { false }
        var isAvailable: Bool { false }
        func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) { throw AmbientVaultError.secureEnclaveUnavailable }
        func unwrapDEK(envelope: AmbientVaultEnvelope, reason: String, allowAuthReuseSeconds: TimeInterval) throws -> SymmetricKey {
            throw AmbientVaultError.secureEnclaveUnavailable
        }
    }

    /// Already sealed around a slide that cannot be: neither its picture nor its words stay.
    func testNoSlideOfASealedSessionStaysReadableWithoutAKey() throws {
        let live = try meeting("sealed-1"), open = try meeting("open-1")
        try keep("Zanzibar merger", in: live)
        let other = try keep("Lunch menu", in: open)
        // This one has lost its picture and has only its words.
        let words = try keep("Zanzibar again", in: live)
        try FileManager.default.removeItem(at: words.fileURL)
        try seal(live)
        let swept = sweep(NoSlideKey())
        XCTAssertEqual(swept, .init(sealed: 1, removed: 1))
        XCTAssertNotNil(CaptureHardwarePack.message(swept))
        XCTAssertNil(CaptureHardwarePack.message(.init(sealed: 3)))
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)))
        XCTAssertEqual(records().map(\.id), [other.id])
    }

    func testTheWordsOfASlideGoWithTheSlide() throws {
        let live = try meeting()
        let slide = try keep("Zanzibar merger", in: live)
        let index = MeetingSearchIndex(databaseURL: tmp.appendingPathComponent("index.sqlite"), slides: slidesRoot)
        defer { index.close() }
        XCTAssertEqual(index.sessions(withSlidesSaying: "zanz merg"), ["m-1"])
        XCTAssertEqual(index.sessions(withSlidesSaying: "zanzibar lunch"), [])
        XCTAssertTrue(AmbientLocalAttachmentStore.remove(id: slide.id, root: slidesRoot))
        XCTAssertEqual(index.sessions(withSlidesSaying: "zanzibar"), [])
        XCTAssertNil(try everything().range(of: Data("Zanzibar".utf8)), "nor is it in the search database")
        XCTAssertEqual(onDisk(), [])
    }

    func testForgetTakesTheSlidesOfThatTimeAndNothingElseOfAMeeting() throws {
        let live = try meeting()
        let now = Date()
        _ = try keep("Old words", in: live, at: now.addingTimeInterval(-3600))
        _ = try keep("Recent words", in: live, at: now.addingTimeInterval(-60))
        let photo = try AmbientLocalAttachmentStore.ingest(
            data: Data("x".utf8), fileExtension: "jpg", as: .cameraPhoto, target: .meeting(id: "m-1", timestampSeconds: 1),
            root: slidesRoot)
        AmbientLocalAttachmentStore.prune(since: now.addingTimeInterval(-900), slidesSince: .at(nil), root: slidesRoot)
        XCTAssertEqual(records().count, 3, "forgetting an Ambient episode names no time for them")
        XCTAssertEqual(AmbientLocalAttachmentStore.prune(since: now.addingTimeInterval(-900), root: slidesRoot), 1)
        XCTAssertEqual(records().compactMap(\.slideText), ["Old words"])
        XCTAssertTrue(records().contains { $0.id == photo.id })
        XCTAssertNil(try everything().range(of: Data("Recent".utf8)))
        XCTAssertEqual(AmbientLocalAttachmentStore.pruneMeeting(id: "m-1", root: slidesRoot), 2)
        XCTAssertEqual(onDisk(), [])
    }

    /// The most a sidecar takes, and it can still be read.
    func testALongSlideIsCutAndReadBack() throws {
        let live = try meeting()
        let slide = try keep(String(repeating: "\"é/\u{1}\n", count: 20_000), in: live)
        let text = try XCTUnwrap(records().first { $0.id == slide.id }?.slideText)
        XCTAssertLessThanOrEqual(text.utf8.count, AmbientLocalAttachmentStore.maxSlideText)
        XCTAssertFalse(text.contains("\u{1}"))
        XCTAssertNil(AmbientLocalAttachmentStore.clippedSlideText(" \n"))
    }

    // MARK: - Triggers

    private final class Desk {
        var done: [String] = []
        var privacy = MacSystemPrivacy.open
        var isRecording = false
        var clock = 100.0
        var later: [() -> Void] = []

        var engine: TriggerEngine {
            var actions = MacSystemActions()
            actions.isRecordingMeeting = { self.isRecording }
            actions.startMeeting = { self.done.append("start"); return true }
            actions.stopMeeting = { self.done.append("stop") }
            actions.markMoment = { self.done.append("mark"); return true }
            actions.pushToTalkDown = { self.done.append("down") }
            actions.pushToTalkUp = { self.done.append("up") }
            actions.setPrivacyMute = { self.done.append("mute \($0)") }
            actions.openQuickCatchUp = { self.done.append("catch up") }
            actions.jogPlayback = { self.done.append("jog \($0)"); return true }
            actions.privacy = { [self] in privacy }
            return TriggerEngine(actions, now: { self.clock }, after: { _, work in self.later.append(work) })
        }
    }

    private let pedal = TriggerControl.hid(.init(vendor: 1, product: 2, page: 9, usage: 1))
    private let pad = TriggerControl.midi(.init(port: 7, kind: .note, channel: 0, number: 36))
    private let dial = TriggerControl.midi(.init(port: 7, kind: .control, channel: 0, number: 20))

    private func binding(_ control: TriggerControl, _ action: TriggerAction) -> TriggerBinding {
        TriggerBinding(control: control, action: action)
    }

    func testADeviceThatGoesMidHoldLetsGoOfTheTalk() {
        for (control, device) in [(pedal, TriggerDevice.hid(1)), (pad, .midi(7))] {
            let desk = Desk(), engine = desk.engine
            engine.update([binding(control, .pushToTalk)], isPaused: false)
            engine.handle(.down, control, on: device)
            engine.handle(.down, control, on: device)
            XCTAssertEqual(desk.done, ["down"])
            engine.deviceGone(.hid(99))
            XCTAssertEqual(desk.done, ["down"], "another device's leaving changes nothing")
            engine.deviceGone(device)
            XCTAssertEqual(desk.done, ["down", "up"])
            engine.handle(.up, control, on: device)
            XCTAssertEqual(desk.done, ["down", "up"], "let go of once")
            // Plugged in again it works again.
            engine.handle(.down, control, on: device)
            engine.handle(.up, control, on: device)
            XCTAssertEqual(desk.done, ["down", "up", "down", "up"])
        }
    }

    func testAHoldEndsWithItsBindingWithYapAndWithTheLockScreen() {
        let ends: [(TriggerEngine) -> Void] = [
            { $0.update([], isPaused: false) }, { $0.update($0.bindings, isPaused: true) }, { $0.releaseAll() },
        ]
        for end in ends {
            let desk = Desk(), engine = desk.engine
            engine.update([binding(pedal, .pushToTalk)], isPaused: false)
            engine.handle(.down, pedal, on: .hid(1))
            end(engine)
            XCTAssertEqual(desk.done, ["down", "up"])
            XCTAssertFalse(engine.isTalking)
        }
    }

    /// No shortcut of Yap's switches Privacy Mute off, so no pedal does.
    func testHardwareTurnsPrivacyMuteOnAndNeverOff() throws {
        let desk = Desk(), engine = desk.engine
        engine.update([binding(pedal, .privacyMute)], isPaused: false)
        for closed in [false, true] {
            desk.privacy = MacSystemPrivacy(privacyLocked: closed, vaultLocked: closed, macLocked: closed)
            engine.handle(.down, pedal, on: .hid(1))
            engine.handle(.up, pedal, on: .hid(1))
        }
        XCTAssertEqual(desk.done, ["mute true", "mute true"], "also behind the lock screen")
        for file in ["TriggerEngine", "HardwareTriggers", "CaptureHardwarePack"] {
            XCTAssertFalse(try source("CaptureHardware/\(file).swift").contains("setPrivacyMute(false)"), file)
        }
        XCTAssertFalse(try source("Hotkey.swift").lowercased().contains("privacymute"), "nor is there a shortcut that does")
    }

    func testNothingElseWorksBehindTheLockScreenOrWhilePaused() {
        for action in TriggerAction.allCases where action != .privacyMute {
            let desk = Desk(), engine = desk.engine
            desk.privacy.macLocked = true
            engine.update([binding(dial, action)], isPaused: false)
            engine.handle(.down, dial, on: .midi(7))
            engine.handle(.turn(3), dial, on: .midi(7))
            engine.handle(.up, dial, on: .midi(7))
            desk.privacy = .open
            engine.update([binding(dial, action)], isPaused: true)
            engine.handle(.down, dial, on: .midi(7))
            engine.handle(.turn(3), dial, on: .midi(7))
            XCTAssertEqual(desk.done, [], action.rawValue)
        }
    }

    func testJogIsHeldToTenMovesASecondAndLosesNoStep() {
        let desk = Desk(), engine = desk.engine
        engine.update([binding(dial, .jog)], isPaused: false)
        // A hundred steps in a tenth of a second.
        for _ in 0..<20 { engine.handle(.turn(1), dial, on: .midi(7)) }
        XCTAssertEqual(desk.done, ["jog 1.0"])
        XCTAssertEqual(desk.later.count, 1)
        desk.clock += 0.1
        desk.later.removeFirst()()
        XCTAssertEqual(desk.done, ["jog 1.0", "jog 19.0"])
        XCTAssertTrue(desk.later.isEmpty)
        desk.clock += 1
        engine.handle(.turn(-500), dial, on: .midi(7))
        XCTAssertEqual(desk.done.last, "jog -30.0")
    }

    func testAPedalOnlyDoesWhatItIsBoundTo() {
        let desk = Desk(), engine = desk.engine
        engine.update([binding(pedal, .meeting), binding(pad, .mark)], isPaused: false)
        engine.handle(.down, pedal, on: .hid(1))
        engine.handle(.up, pedal, on: .hid(1))
        desk.isRecording = true
        engine.handle(.down, pad, on: .midi(7))
        engine.handle(.down, pedal, on: .hid(1))
        engine.handle(.down, dial, on: .midi(7))
        XCTAssertEqual(desk.done, ["start", "mark", "stop"])
    }

    // MARK: - MIDI

    func testMIDIReadsNotesAndControlsAndStepsOverTheRest() {
        // Note on, SysEx whose data looks like a note, clock, 128-bit data, control change, note off.
        let words: [UInt32] = [
            0x2090_3C7F, 0x3016_2090, 0x2090_4040, 0x10F8_0000, 0x5000_2090, 0x2090_1111, 0x2090_2222, 0x2090_3333,
            0x20B1_0705, 0x2080_3C00, 0x20E0_0040,
        ]
        XCTAssertEqual(MIDITriggerParser.parse(words), [
            .init(kind: .note, channel: 0, number: 0x3C, value: 0x7F), .init(kind: .control, channel: 1, number: 7, value: 5),
            .init(kind: .note, channel: 0, number: 0x3C, value: 0),
        ])
        XCTAssertEqual(MIDITriggerParser.parse([0x3016_0102]), [], "cut short")

        func event(_ value: Int, _ reading: TriggerReading, last: Int? = nil) -> TriggerEvent? {
            MIDITriggerParser.event(.init(kind: .control, channel: 0, number: 1, value: value), reading: reading, last: last)
        }
        XCTAssertEqual([event(127, .press), event(64, .press), event(63, .press)], [.down, .down, .up])
        XCTAssertEqual([event(2, .steps), event(126, .steps), event(0, .steps)], [.turn(2), .turn(-2), nil])
        XCTAssertEqual([event(90, .position), event(90, .position, last: 80), event(80, .position, last: 80)], [nil, .turn(10), nil])
        XCTAssertEqual(MIDITriggerParser.event(.init(kind: .note, channel: 0, number: 1, value: 0), reading: .press, last: nil), .up)
    }

    /// The same without CoreMIDI, which not every shell has: the port goes, and what was on its way
    /// from it comes too late.
    func testAPortThatWentIsNotHeardAnyMore() {
        var system = MIDITriggerSource.System()
        system.connect = { _, _, _ in true }
        system.disconnect = { _, _ in }
        let source = MIDITriggerSource(system: system)
        var heard: [String] = []
        source.onEvent = { event, _, device, name in heard.append("\(event) \(device) \(name)") }
        source.onGone = { heard.append("gone \($0)") }
        source.found([7: (endpoint: 70, name: "Pedal"), 8: (endpoint: 80, name: "Pads")])
        source.deliver([(.down, pad)], from: 7)
        source.found([8: (endpoint: 80, name: "Pads")])
        source.deliver([(.down, pad)], from: 7)
        XCTAssertEqual(heard, ["down midi(7) Pedal", "gone midi(7)"])
        // The same number on another endpoint was away in between.
        source.found([8: (endpoint: 81, name: "Pads")])
        XCTAssertEqual(heard.last, "gone midi(8)")
    }

    /// Every port listened to, then the port that listens, then the client: the same whether it is
    /// stopped or simply let go of, and once.
    func testMIDIIsTakenDownInOrderHoweverItEnds() {
        var done: [String] = []
        var system = MIDITriggerSource.System()
        system.connect = { input, endpoint, _ in
            done.append("connect \(input) \(endpoint)")
            return endpoint != 90
        }
        system.disconnect = { done.append("disconnect \($0) \($1)") }
        system.disposePort = { done.append("port \($0)") }
        system.disposeClient = { done.append("client \($0)") }
        for isStopped in [true, false] {
            var source: MIDITriggerSource? = MIDITriggerSource(system: system, client: 1, input: 2)
            var gone: [TriggerDevice] = []
            source?.onGone = { gone.append($0) }
            // The last would not be listened to, so there is nothing to let go of.
            source?.found([7: (endpoint: 70, name: "Pedal"), 8: (endpoint: 80, name: "Pads"), 9: (endpoint: 90, name: "")])
            done = []
            if isStopped {
                source?.stop()
                XCTAssertEqual(source?.isRunning, false)
                XCTAssertEqual(gone, [.midi(7), .midi(8)])
                source?.stop()
            }
            source = nil
            XCTAssertEqual(Set(done.prefix(2)), ["disconnect 2 70", "disconnect 2 80"])
            XCTAssertEqual(Array(done.dropFirst(2)), ["port 2", "client 1"])
        }
        // A client whose port could not be made.
        done = []
        MIDITriggerSource(system: system, client: 1).stop()
        XCTAssertEqual(done, ["client 1"])
    }

    /// From a device's own source to the dictation it holds open.
    func testBothSourcesLetGoOfATalkWhenTheirDeviceGoes() {
        for (control, device) in [(pedal, TriggerDevice.hid(1)), (pad, .midi(7))] {
            var done: [String] = []
            var actions = MacSystemActions()
            actions.privacy = { .open }
            actions.pushToTalkDown = { done.append("down") }
            actions.pushToTalkUp = { done.append("up") }
            let triggers = HardwareTriggers()
            triggers.start(actions)
            var settings = MacCaptureHardwareConfig()
            settings.triggers = [binding(control, .pushToTalk)]
            triggers.apply(settings, isPaused: false)
            XCTAssertFalse(triggers.hid.isRunning, "HID is off")
            let onEvent = device == .midi(7) ? triggers.midi.onEvent : triggers.hid.onEvent
            let onGone = device == .midi(7) ? triggers.midi.onGone : triggers.hid.onGone
            onEvent?(.down, control, device, "")
            XCTAssertEqual(done, ["down"])
            onGone?(device)
            XCTAssertEqual(done, ["down", "up"])
            // And when the screen locks.
            onEvent?(.down, control, device, "")
            triggers.letGo()
            XCTAssertEqual(done, ["down", "up", "down", "up"])
            triggers.shutdown()
            XCTAssertFalse(triggers.midi.isRunning)
        }
    }

    /// Through CoreMIDI itself: a port that is pulled out while a note is held.
    func testAMIDIPortThatGoesIsToldOf() throws {
        var client = MIDIClientRef(), port = MIDIEndpointRef()
        guard MIDIClientCreateWithBlock("Yap test" as CFString, &client, nil) == noErr,
              MIDISourceCreateWithProtocol(client, "Yap test pedal" as CFString, ._1_0, &port) == noErr
        else { throw XCTSkip("CoreMIDI is not there") }
        defer { MIDIClientDispose(client) }
        let number = Int32(918_273_645)
        guard MIDIObjectSetIntegerProperty(port, kMIDIPropertyUniqueID, number) == noErr else { throw XCTSkip("no number") }

        let source = MIDITriggerSource()
        XCTAssertFalse(source.isRunning)
        source.run([:], learning: false)
        XCTAssertFalse(source.isRunning, "nothing is bound")
        let control = TriggerControl.MIDIControl(port: number, kind: .note, channel: 0, number: 60)
        var heard: [TriggerEvent] = [], gone: [TriggerDevice] = []
        source.onEvent = { event, control, device, _ in
            XCTAssertEqual(device, .midi(number))
            if case .midi(let midi) = control { XCTAssertEqual(midi.number, 60) }
            heard.append(event)
        }
        source.onGone = { gone.append($0) }
        source.run([control: .press], learning: false)
        XCTAssertTrue(source.isRunning)

        var list = MIDIEventList()
        let packet = MIDIEventListInit(&list, ._1_0)
        // A note nobody bound, a SysEx, and the one that is bound.
        let words: [UInt32] = [0x2090_3D7F, 0x3016_2090, 0x2090_3C7F, 0x2090_3C7F]
        _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, words.count, words)
        XCTAssertEqual(MIDIReceivedEventList(port, &list), noErr)
        wait { !heard.isEmpty }
        XCTAssertEqual(heard, [.down])
        MIDIEndpointDispose(port)
        wait { !gone.isEmpty }
        XCTAssertEqual(gone, [.midi(number)])
        source.stop()
        XCTAssertFalse(source.isRunning)
    }

    // MARK: - HID

    func testKeyboardsAndMiceAreNotReadWithoutBeingAskedFor() {
        typealias Usage = HIDDevicePolicy.Usage
        let keyboard = Usage(page: 1, usage: 6), keypad = Usage(page: 1, usage: 7), mouse = Usage(page: 1, usage: 2)
        let consumer = Usage(page: 12, usage: 1), joystick = Usage(page: 1, usage: 4), own = Usage(page: 0xFF00, usage: 1)
        for usages in [[consumer], [joystick], [own], [consumer, own]] {
            XCTAssertTrue(HIDDevicePolicy.allows(usages, isBuiltIn: false, keyboards: false))
        }
        for usages in [[keyboard], [keypad], [mouse], [consumer, keyboard], [own, mouse]] {
            XCTAssertFalse(HIDDevicePolicy.allows(usages, isBuiltIn: false, keyboards: false))
            XCTAssertTrue(HIDDevicePolicy.allows(usages, isBuiltIn: false, keyboards: true))
        }
        XCTAssertFalse(HIDDevicePolicy.allows([keyboard], isBuiltIn: true, keyboards: true), "never the Mac's own")
        XCTAssertFalse(HIDDevicePolicy.allows([], isBuiltIn: false, keyboards: true))

        XCTAssertEqual(HIDDevicePolicy.event(value: 1, isRelative: false, reading: .press, last: nil), .down)
        XCTAssertEqual(HIDDevicePolicy.event(value: 0, isRelative: false, reading: .press, last: 1), .up)
        XCTAssertEqual(HIDDevicePolicy.event(value: -2, isRelative: true, reading: .steps, last: nil), .turn(-2))
        XCTAssertEqual(HIDDevicePolicy.event(value: 7, isRelative: false, reading: .position, last: 9), .turn(-2))
    }

    func testNobodyListensUntilSomethingIsBoundAndHIDIsOff() {
        let safe = MacCaptureHardwareConfig()
        XCTAssertFalse(safe.hidDevices)
        XCTAssertFalse(safe.hidKeyboards)
        XCTAssertTrue(safe.triggers.isEmpty)
        typealias Listeners = HardwareTriggers.Listeners
        XCTAssertEqual(Listeners(safe, isPaused: false), Listeners(MacCaptureHardwareConfig(), isPaused: true))

        var bound = safe
        bound.triggers = [binding(pedal, .mark), binding(dial, .jog), binding(.key(spec: "f13"), .mark)]
        XCTAssertTrue(Listeners(bound, isPaused: false).hid.isEmpty, "HID is off until it is switched on")
        XCTAssertEqual(Listeners(bound, isPaused: false).midi.values.map { $0 }, [.steps])
        bound.hidDevices = true
        XCTAssertEqual(Listeners(bound, isPaused: false).hid.count, 1)
        XCTAssertTrue(Listeners(bound, isPaused: true).midi.isEmpty)

        let source = HIDTriggerSource()
        source.run([:], keyboards: false, learning: false)
        XCTAssertFalse(source.isRunning)
        source.run([.init(vendor: 0xFFFE, product: 0xFFFE, page: 9, usage: 1): .press], keyboards: false, learning: false)
        XCTAssertTrue(source.isRunning)
        source.run([:], keyboards: false, learning: false)
        XCTAssertFalse(source.isRunning)
    }

    /// Never taken for Yap alone, asked for in one place only, and nothing of it is logged.
    func testNoDeviceIsSeizedAndNothingIsLogged() throws {
        let files = ["HIDTriggerSource", "MIDITriggerSource", "TriggerEngine", "TriggerBindings", "HardwareTriggers", "HardwareTriggerSettings"]
        for file in files {
            let text = try source("CaptureHardware/\(file).swift")
            for word in ["Log.", "print(", "NSLog", "os_log", "Logger(", "SeizeDevice", "IOHIDManagerOpen", "InputReportCallback"] {
                XCTAssertFalse(text.contains(word), "\(file): \(word)")
            }
            XCTAssertEqual(text.contains("IOHIDRequestAccess"), file == "HIDTriggerSource", file)
            XCTAssertEqual(text.contains("askToReadKeyboards()"), ["HIDTriggerSource", "HardwareTriggerSettings"].contains(file), file)
        }
    }

    func testLearningTakesAPressThatEndsOrADialThatTurns() {
        var learner = TriggerLearner()
        XCTAssertNil(learner.heard(.up, pedal), "at rest")
        XCTAssertNil(learner.heard(.down, pedal))
        XCTAssertNil(learner.heard(.up, pad))
        XCTAssertEqual(learner.heard(.up, pedal), pedal)
        XCTAssertEqual(learner.heard(.turn(1), pedal), pedal)
        XCTAssertNil(learner.heard(.up, dial))
        XCTAssertNil(learner.heard(.up, dial))
        XCTAssertEqual(learner.heard(.up, dial), dial, "an endless dial turned one way")
    }

    func testTriggerSettingsAreReadTolerantly() throws {
        var hardware = MacCaptureHardwareConfig()
        hardware.triggers = [binding(pedal, .pushToTalk), binding(dial, .scrub), binding(.key(spec: "f13"), .mark)]
        hardware.hidDevices = true
        hardware.mutedWhileRecording = ["com.spotify.client"]
        let data = try JSONEncoder().encode(hardware)
        XCTAssertEqual(try JSONDecoder().decode(MacCaptureHardwareConfig.self, from: data), hardware)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var triggers = try XCTUnwrap(object["triggers"] as? [Any])
        triggers.insert(["action": "fly", "id": "x"], at: 1)
        triggers.append(4)
        object["triggers"] = triggers
        object["hidKeyboards"] = "yes"
        let damaged = try JSONDecoder().decode(MacCaptureHardwareConfig.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(damaged, hardware)
    }

    // MARK: - Keys that pedals type

    private func press(_ monitor: HotkeyMonitor, _ code: CGKeyCode, down: Bool, _ flags: CGEventFlags = []) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
        event.flags = flags
        return monitor.handle(type: down ? .keyDown : .keyUp, event: event)
    }

    func testAPedalThatTypesComesThroughTheShortcutTap() throws {
        let keys = HotkeyTriggerKeys()
        var heard: [TriggerEvent] = []
        keys.onEvent = { event, _ in heard.append(event) }
        keys.update([binding(.key(spec: "f13"), .pushToTalk), binding(.key(spec: "f18"), .mark), binding(.key(spec: "b"), .mark)])
        let monitor = HotkeyMonitor(specs: [try HotkeySpec.parse("f18")])
        monitor.triggerKeys = keys
        var talked = 0
        monitor.onDown = { _ in talked += 1 }

        XCTAssertTrue(try press(monitor, 105, down: true))
        XCTAssertTrue(try press(monitor, 105, down: true), "repeating")
        XCTAssertTrue(try press(monitor, 105, down: false))
        wait { heard.count == 2 }
        XCTAssertEqual(heard, [.down, .up])
        XCTAssertFalse(try press(monitor, 105, down: true, .maskCommand), "another key")
        XCTAssertFalse(try press(monitor, 11, down: true), "a letter is never taken")
        XCTAssertTrue(try press(monitor, 79, down: true))
        XCTAssertEqual(talked, 1, "a dictation key stays one")
        XCTAssertEqual(heard.count, 2)
        XCTAssertNil(TriggerControl.usableKey("double:f13"))
        XCTAssertNil(TriggerControl.usableKey("shift+b"))
        XCTAssertNotNil(TriggerControl.usableKey("ctrl+b"))
    }

    /// Pulled out while down, a keyboard may never say that its key came up.
    func testAKeyThatIsNoLongerDownIsLetGoOf() {
        let keys = HotkeyTriggerKeys()
        var heard: [TriggerEvent] = []
        var isDown = false
        keys.isDown = { _ in isDown }
        keys.onEvent = { event, _ in heard.append(event) }
        keys.update([binding(.key(spec: "f13"), .pushToTalk)])
        XCTAssertTrue(keys.handle(isDown: true, keyCode: 105, flags: [], isRepeat: false, taken: []))
        keys.checkHeld()
        isDown = true
        keys.checkHeld()
        wait { heard.count == 1 }
        XCTAssertEqual(heard, [.down], "one that was never seen down is waited for")
        isDown = false
        keys.checkHeld()
        wait { heard.count == 2 }
        XCTAssertEqual(heard, [.down, .up])
    }

    // MARK: - Whom a recording hears

    private func process(_ object: UInt32, _ owners: String..., playing: Bool = false, microphone: Bool = false) -> AudioProcess {
        AudioProcess(object: object, pid: pid_t(object) + 1000, owners: owners, isPlaying: playing, hasMicrophone: microphone)
    }

    private var yap: AudioProcess { AudioProcess(object: 1, pid: 42, owners: ["com.yap-dictate.app"], isPlaying: true, hasMicrophone: true) }

    private func plan(
        _ processes: [AudioProcess], _ rules: AudioCaptureRules = AudioCaptureRules(), media: Set<String> = [], mutes: Bool = true
    ) -> AudioTapPlan {
        AudioCaptureProfileResolver.plan(
            processes: processes, rules: rules, alsoExcluded: media, mutes: mutes, ownPID: 42, ownBundleIDs: ["com.yap-dictate.app"])
    }

    func testWithoutACallEverythingButWhatIsLeftOutIsHeard() {
        let spotify = process(3, "com.spotify.client", playing: true), bank = process(4, "com.example.bank.helper", playing: true)
        let everything = plan([yap, spotify, bank])
        XCTAssertEqual(everything.scope, .allBut([1]))
        let left = plan([yap, spotify, bank], AudioCaptureRules(excluded: ["com.example.bank"]), media: ["com.spotify.client"])
        XCTAssertEqual(left.scope, .allBut([1, 3, 4]))
        XCTAssertEqual(left.muted, [])
    }

    func testDuringACallOnlyTheCallIsHeard() {
        let zoom = process(5, "us.zoom.xos", playing: true, microphone: true), music = process(6, "com.apple.Music", playing: true)
        XCTAssertEqual(plan([yap, zoom, music]).scope, .only([5]))
        XCTAssertEqual(plan([yap, zoom, music], AudioCaptureRules(callsAlone: false)).scope, .allBut([1]))
        XCTAssertEqual(plan([yap, process(5, "us.zoom.xos")]).scope, .allBut([1]), "open, and not in a call")
        // The user decides, also about a call.
        XCTAssertEqual(plan([yap, zoom, music], AudioCaptureRules(excluded: ["us.zoom.xos"])).scope, .allBut([1, 5]))
    }

    /// A page is on a call only while the browser's helper has the microphone.
    func testABrowserIsACallOnlyWithTheMicrophone() {
        func chrome(_ microphone: Bool) -> [AudioProcess] {
            [yap, process(7, "com.google.Chrome.helper", "com.google.Chrome", playing: true, microphone: microphone),
             process(8, "com.google.Chrome", playing: false), process(9, "com.apple.Music", playing: true)]
        }
        XCTAssertEqual(plan(chrome(false)).scope, .allBut([1]))
        XCTAssertEqual(plan(chrome(true)).scope, .only([7, 8]))
        let safari = [yap, process(10, "com.apple.WebKit.GPU", playing: true, microphone: true)]
        XCTAssertEqual(plan(safari).scope, .only([10]))
        XCTAssertEqual(plan(safari, AudioCaptureRules(excluded: ["com.apple.Safari"])).scope, .allBut([1, 10]))
        // macOS listening for "Hey Siri" is not a call.
        XCTAssertEqual(plan([yap, process(11, "com.apple.corespeechd", microphone: true)]).scope, .allBut([1]))
    }

    /// Hearing the wrong app loses a call; hearing everything does not.
    func testAnyDoubtHearsEverything() {
        let zoom = process(5, "us.zoom.xos", playing: true)
        XCTAssertEqual(plan([yap, zoom, process(12, "com.example.NewCallApp", playing: true, microphone: true)]).scope, .allBut([1]))
        XCTAssertEqual(plan([yap, zoom, process(7, "com.google.Chrome.helper", playing: true)]).scope, .allBut([1]))
    }

    func testMutingIsAskedForAndNeverOfACallOrAnExcludedApp() {
        let music = process(6, "com.apple.Music", playing: true), zoom = process(5, "us.zoom.xos", playing: true, microphone: true)
        XCTAssertEqual(MacCaptureHardwareConfig().mutedWhileRecording, [])
        XCTAssertEqual(plan([yap, music]).muted, [])
        let rules = AudioCaptureRules(muted: ["com.apple.Music", "us.zoom.xos", "com.yap-dictate.app"])
        let muted = plan([yap, music, zoom], rules)
        XCTAssertEqual(muted.muted, [6])
        XCTAssertEqual(muted.scope, .only([5]))
        XCTAssertEqual(plan([yap, music], rules).scope, .allBut([1, 6]), "what is muted is not recorded")
        XCTAssertEqual(plan([yap, music], rules, mutes: false).muted, [], "Ambient, or paused")
        let both = AudioCaptureRules(excluded: ["com.apple.Music"], muted: ["com.apple.Music"])
        XCTAssertEqual(plan([yap, music], both).muted, [], "an excluded app is not even tapped to mute it")
    }

    func testYapIsLeftOutOfEveryPlan() {
        let others = [
            process(5, "us.zoom.xos", playing: true, microphone: true), process(6, "com.apple.Music", playing: true),
            process(7, "com.google.Chrome.helper", playing: true, microphone: true),
        ]
        // By its number, by its name, and as a helper of it.
        let selves = [yap, AudioProcess(object: 1, pid: 42, owners: []), process(1, "com.yap-dictate.app.worker", playing: true, microphone: true)]
        for own in selves {
            for count in 0...others.count {
                for rules in [AudioCaptureRules(), AudioCaptureRules(callsAlone: false), AudioCaptureRules(muted: ["com.yap-dictate.app"]),
                              AudioCaptureRules(excluded: ["us.zoom.xos"], muted: ["com.apple.Music"])] {
                    let made = plan([own] + others.prefix(count), rules)
                    XCTAssertFalse(made.hears(1))
                    XCTAssertFalse(made.muted.contains(1))
                    XCTAssertTrue(made.forbidden.contains(1))
                }
            }
        }
    }

    /// An app that opens, or joins a call, while a recording runs.
    func testATapIsMadeAgainWhenAnAppComesMeanwhile() {
        let rules = AudioCaptureRules(excluded: ["com.example.bank"])
        let music = process(6, "com.apple.Music", playing: true), bank = process(4, "com.example.bank", playing: true)
        let zoom = process(5, "us.zoom.xos", playing: true, microphone: true)
        var planner = AudioTapPlanner()
        planner.opened(plan([yap, music], rules))
        XCTAssertEqual(planner.consider(plan([yap, music, process(13, "com.example.editor")], rules), at: 0), .keep)
        XCTAssertEqual(planner.consider(plan([yap, music, bank], rules), at: 1), .rebuild, "an excluded app, at once")

        planner.opened(plan([yap, music], rules))
        XCTAssertEqual(planner.consider(plan([yap, music, zoom], rules), at: 1), .wait(1))
        XCTAssertEqual(planner.consider(plan([yap, music], rules), at: 1.5), .keep, "only a chime")
        XCTAssertEqual(planner.consider(plan([yap, music, zoom], rules), at: 2), .wait(1))
        XCTAssertEqual(planner.consider(plan([yap, music, zoom], rules), at: 3), .rebuild)

        planner.opened(plan([yap, music, zoom], rules))
        let helper = process(14, "us.zoom.xos.audio", playing: true)
        XCTAssertEqual(planner.consider(plan([yap, music, zoom, helper], rules), at: 4), .rebuild)
        var out = rules
        out.excluded.append("us.zoom.xos")
        XCTAssertEqual(planner.consider(plan([yap, music, zoom], out), at: 4), .rebuild, "excluded in Settings meanwhile")
        planner.opened(nil)
        XCTAssertEqual(planner.consider(plan([yap]), at: 5), .rebuild)
    }

    func testTheTapFollowsAppsAndSettings() throws {
        let recorder = try source("Meeting/MeetingRecorder.swift")
        for part in [
            "NSWorkspace.didLaunchApplicationNotification", "CallAudioListeners.processProperties()",
            "AudioCapturePolicy.shared.listen", "!plan.hears(own)", "monoMixdownOfProcesses: objects",
        ] { XCTAssertTrue(recorder.contains(part), part) }

        let policy = AudioCapturePolicy()
        let told = Counter()
        let number = policy.listen { told.add() }
        policy.set(AudioCaptureRules(excluded: ["a"]))
        policy.set(AudioCaptureRules(excluded: ["a"]))
        XCTAssertEqual(told.count, 1)
        policy.stopListening(number)
        policy.set(AudioCaptureRules())
        XCTAssertEqual(told.count, 1)
    }

    /// What CoreAudio says of this process, and what is planned with it.
    /// Whatever step CoreAudio refuses, what was made before it goes, once, last first.
    @available(macOS 14.2, *)
    func testMutingThatFailsPartWayLeavesNothingBehind() {
        let id: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }
        func done(refusing step: String?) -> (made: Bool, during: [String], after: [String]) {
            var done: [String] = []
            var system = AppSilencer.System()
            system.makeTap = { _ in step == "tap" ? nil : 5 }
            system.makeDevice = { _ in step == "device" ? nil : 6 }
            system.makeReader = { _ in step == "reader" ? nil : id }
            system.start = { _, _ in step != "start" }
            system.stop = { device, _ in done.append("stop \(device)") }
            system.destroyReader = { device, _ in done.append("reader \(device)") }
            system.destroyDevice = { done.append("device \($0)") }
            system.destroyTap = { done.append("tap \($0)") }
            var silencer = AppSilencer([1], system: system)
            let made = silencer != nil, during = done
            silencer = nil
            return (made, during, done)
        }
        let all = ["stop 6", "reader 6", "device 6", "tap 5"]
        for (step, expected) in [("tap", []), ("device", ["tap 5"]), ("reader", ["device 6", "tap 5"]), ("start", all)] {
            let result = done(refusing: step)
            XCTAssertFalse(result.made, step)
            XCTAssertEqual(result.after, expected, step)
        }
        let whole = done(refusing: nil)
        XCTAssertTrue(whole.made)
        XCTAssertEqual(whole.during, [])
        XCTAssertEqual(whole.after, all)
    }

    func testThisProcessIsFoundAndLeftOut() throws {
        guard let processes = CallAudioGuard.audioProcesses() else { throw XCTSkip("CoreAudio does not say") }
        guard let own = processes.first(where: { $0.pid == getpid() }) else { throw XCTSkip("CoreAudio does not know this process") }
        XCTAssertFalse(AudioCaptureProfileResolver.plan(processes: processes, rules: AudioCaptureRules(), mutes: true).hears(own.object))
    }

    func testAnAppHasOneRuleAndExcludedAppsAreKeptInOnePlace() {
        var config = Config()
        RecordedAppsSettings.set(.exclude, for: "a.b", in: &config)
        XCTAssertEqual(config.ambientExcludedApps, ["a.b"])
        RecordedAppsSettings.set(.mute, for: "a.b", in: &config)
        XCTAssertEqual(config.ambientExcludedApps, [])
        XCTAssertEqual(config.system.captureHardware.mutedWhileRecording, ["a.b"])
        config.ambientExcludedApps = ["a.b"]
        XCTAssertEqual(RecordedAppsSettings.apps(in: config), ["a.b"])
        XCTAssertEqual(RecordedAppsSettings.rule(for: "a.b", in: config), .exclude)
        RecordedAppsSettings.set(nil, for: "a.b", in: &config)
        XCTAssertEqual(RecordedAppsSettings.apps(in: config), [])
    }

    // MARK: - Helpers

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    private func wait(_ seconds: TimeInterval = 10, until isDone: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/yap-helper/\(path)"), encoding: .utf8)
    }
}
