import Foundation
import SQLite3
import XCTest
@testable import YapCore
@testable import YapSearch

/// The locked camera: what Yap tells it, what it leaves for Yap, that a photo of its says so for good,
/// and that those are found, and not under Privacy Lock.
final class YapLockedCameraTests: XCTestCase {
    private let taken = Date(timeIntervalSince1970: 1_766_000_000.25)
    private let id = UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")!
    private let meeting = UUID(uuidString: "9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D")!
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-locked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - What Yap Tells It

    private func context(_ json: String) throws -> YapCameraCaptureContext {
        try JSONDecoder().decode(YapCameraCaptureContext.self, from: Data(json.utf8))
    }

    func testTheUsersCameraSurvivesTheTripToTheLockedOne() throws {
        for theme in YapCameraThemeID.allCases {
            for deck in YapHardwareDeckStyle.allCases {
                for ratio in YapCameraAspectRatio.allCases {
                    let context = YapCameraCaptureContext(
                        preferredKind: .ambientPhoto, isMeetingActive: true, meetingId: meeting, selectedThemeID: theme, deckStyle: deck,
                        opticsNatural: true, aspectRatio: ratio, hapticsEnabled: false, clipQuality: .uhd4K, isPrivacyLocked: true)
                    let data = try JSONEncoder().encode(context)
                    XCTAssertEqual(try JSONDecoder().decode(YapCameraCaptureContext.self, from: data), context)
                    // iOS allows an app context 4 KB.
                    XCTAssertLessThan(data.count, 1_024)
                }
            }
        }
    }

    func testAContextFromABuildBeforeTheThemesStillReads() throws {
        let old = try context(#"{"preferredKind":"slide","isMeetingActive":true,"meetingId":"\#(meeting.uuidString)"}"#)
        XCTAssertEqual(old, YapCameraCaptureContext(preferredKind: .slide, isMeetingActive: true, meetingId: meeting))
        XCTAssertEqual(old.selectedThemeID, .classic)
        XCTAssertEqual(old.deckStyle, .monolith)
        XCTAssertFalse(old.opticsNatural)
        XCTAssertEqual(old.aspectRatio, .native)
        XCTAssertTrue(old.hapticsEnabled)
        XCTAssertEqual(old.clipQuality, .hd1080)
        XCTAssertTrue(old.isPrivacyLocked, "it said nothing of a lock")
    }

    func testOneFieldThatCannotBeReadCostsNoneOfTheOthers() throws {
        let odd = try context("""
            {"selectedThemeID":"hologram","deckStyle":7,"opticsNatural":true,"aspectRatio":"3:7","hapticsEnabled":"no",
             "clipQuality":"8K","isPrivacyLocked":false,"somethingNew":1}
            """)
        XCTAssertEqual(odd, YapCameraCaptureContext(opticsNatural: true, isPrivacyLocked: false))
        XCTAssertEqual(try context(#"{"selectedThemeID":"dataBack","clipQuality":"8K"}"#).selectedThemeID, .dataBack)
    }

    func testAPrivacyLockNobodySaidIsOffIsOn() throws {
        XCTAssertTrue(YapCameraCaptureContext().isPrivacyLocked)
        XCTAssertTrue(YapCameraCaptureContext(activeMeetingId: meeting).isPrivacyLocked)
        XCTAssertTrue(YapCameraCaptureContext(activeMeetingId: nil).isPrivacyLocked)
        XCTAssertTrue(try context("{}").isPrivacyLocked)
        for value in ["\"no\"", "null", "0.5", "{}"] {
            XCTAssertTrue(try context("{\"isPrivacyLocked\":\(value)}").isPrivacyLocked, value)
        }
        XCTAssertTrue(try context("[]").isPrivacyLocked, "not a context at all")
        XCTAssertFalse(try context(#"{"isPrivacyLocked":false}"#).isPrivacyLocked)
    }

    /// Who the user is, what they said and what a look or a recipe is called stay in Yap.
    func testTheContextHasNothingOfTheUsersInIt() throws {
        let data = try JSONEncoder().encode(YapCameraCaptureContext(isMeetingActive: true, meetingId: meeting))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), [
            "preferredKind", "isMeetingActive", "meetingId", "selectedThemeID", "deckStyle", "opticsNatural", "aspectRatio",
            "hapticsEnabled", "clipQuality", "isPrivacyLocked"
        ])
    }

    // MARK: - What It Leaves

    func testAPhotosNameSaysWhatItIsToBecome() throws {
        let setup = YapLockedCaptureSetup(isNatural: true, ratio: .panorama, viewWidth: 402, viewHeight: 874)
        let file = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken, id: id, meetingId: meeting, setup: setup)
        XCTAssertEqual(
            file.fileName,
            "yap-snap_ambientPhoto_1766000000250_\(id.uuidString)_\(meeting.uuidString)_opt-snap-n-65x24-402x874.jpg")
        for mode in YapLockedCaptureSetup.Mode.allCases {
            for ratio in YapCameraAspectRatio.allCases {
                for isNatural in [false, true] {
                    for meetingId in [nil, meeting] {
                        for isClip in [false, true] {
                            let file = YapLockedCaptureFile(
                                kind: .whiteboard, capturedAt: taken, id: id, meetingId: meetingId, isClip: isClip,
                                setup: YapLockedCaptureSetup(mode: mode, isNatural: isNatural, ratio: ratio, viewWidth: 874, viewHeight: 402))
                            XCTAssertEqual(YapLockedCaptureFile(fileName: file.fileName), file, file.fileName)
                        }
                    }
                }
            }
        }
        XCTAssertTrue(setup.viewport == YapFramelineViewport(width: 402, height: 874, isLandscape: false))
    }

    func testAnOrdinaryPhotoIsNamedAsItAlwaysWas() throws {
        let file = YapLockedCaptureFile(kind: .slide, capturedAt: taken, id: id, setup: YapLockedCaptureSetup(viewWidth: 402, viewHeight: 874))
        XCTAssertEqual(file.fileName, "yap-snap_slide_1766000000250_\(id.uuidString).jpg")
        XCTAssertEqual(try XCTUnwrap(YapLockedCaptureFile(fileName: file.fileName)).setup, YapLockedCaptureSetup())
    }

    /// The photo is what matters. What it was to become is not worth losing it for.
    func testASetupThatCannotBeReadCostsNoPhoto() throws {
        for odd in ["opt-", "opt-hologram-n-4x3-1x1", "opt-snap-q-4x3-1x1", "opt-snap-n-9x9-1x1", "opt-snap-n-16x9--5x7", "opt-snap-n-16x9-99999x7", "opt-a-b-c-d-e"] {
            let file = try XCTUnwrap(YapLockedCaptureFile(fileName: "yap-snap_slide_1766000000250_\(id.uuidString)_\(meeting.uuidString)_\(odd).jpg"), odd)
            XCTAssertEqual(file.setup, YapLockedCaptureSetup(), odd)
            XCTAssertEqual(file.meetingId, meeting, odd)
        }
        // And one that is not a setup is still no name of Yap's.
        XCTAssertNil(YapLockedCaptureFile(fileName: "yap-snap_slide_1766000000250_\(id.uuidString)_\(meeting.uuidString)_opt.jpg"))
    }

    func testWhatIsThereToBeReadIsKeptWhole() {
        for mode in [YapLockedCaptureSetup.Mode.scan, .page] {
            let setup = YapLockedCaptureSetup(mode: mode, isNatural: true, ratio: .square, viewWidth: 402, viewHeight: 874)
            XCTAssertTrue(setup.isDocument)
            XCTAssertFalse(setup.isNatural)
            XCTAssertEqual(setup.ratio, .native)
        }
        // Lines nobody saw cut nothing.
        XCTAssertEqual(YapLockedCaptureSetup(ratio: .square).ratio, .native)
    }

    // MARK: - Provenance

    func testAMomentFromBeforeItWasNotTakenWhileLocked() throws {
        let old = Data(#"{"id":"\#(id.uuidString)","capturedAt":"2026-12-01T10:00:00Z","kind":"ambientPhoto","imageFilename":"","dateKey":"2026-12-01","useAsDayCover":false}"#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertFalse(try decoder.decode(YapVisualMoment.self, from: old).capturedWhileLocked)
        for odd in ["\"maybe\"", "null", "[]"] {
            let text = try XCTUnwrap(String(data: old, encoding: .utf8)).replacingOccurrences(of: "\"useAsDayCover\"", with: "\"capturedWhileLocked\":\(odd),\"useAsDayCover\"")
            XCTAssertFalse(try decoder.decode(YapVisualMoment.self, from: Data(text.utf8)).capturedWhileLocked, odd)
        }
    }

    func testAMomentKeepsItAndAnOrdinaryOneIsWrittenAsBefore() throws {
        let locked = YapVisualMoment(id: id, capturedAt: taken, kind: .ambientPhoto, capturedWhileLocked: true)
        let data = try JSONEncoder().encode(locked)
        XCTAssertEqual(try JSONDecoder().decode(YapVisualMoment.self, from: data), locked)
        let ordinary = try JSONEncoder().encode(YapVisualMoment(id: id, capturedAt: taken, kind: .ambientPhoto))
        XCTAssertFalse(try XCTUnwrap(String(data: ordinary, encoding: .utf8)).contains("capturedWhileLocked"))
    }

    /// Through the intake the app uses, into the store, and read by another process.
    @MainActor
    func testWhatComesInFromTheLockedCameraSaysSoForGood() async throws {
        let suite = "yap-locked-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let files = [
            YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken),
            YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken.addingTimeInterval(1), isClip: true)
        ]
        let take: @MainActor (URL, YapLockedCaptureFile) async -> Bool = { _, file in
            store.addVisualMoment(
                YapVisualMoment(capturedAt: file.capturedAt, kind: file.kind, capturedWhileLocked: file.capturedWhileLocked), jpegData: Data("photo".utf8))
        }
        let before = YapLockedCaptureIntake.takeClip
        defer { YapLockedCaptureIntake.takeClip = before }
        YapLockedCaptureIntake.takeClip = take
        var names = files.map(\.fileName)
        let intake = YapLockedCaptureIntake(
            mayImport: { true }, listing: { _ in names }, take: take, remove: { url in names.removeAll { $0 == url.lastPathComponent } }, handBack: { _ in })
        await intake.importSession(at: folder)
        XCTAssertTrue(store.addVisualMoment(YapVisualMoment(capturedAt: taken.addingTimeInterval(2), kind: .ambientPhoto), jpegData: Data("photo".utf8)))

        let other = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let moments = other.loadVisualMoments().sorted { $0.capturedAt < $1.capturedAt }
        XCTAssertEqual(moments.map(\.capturedWhileLocked), [true, true, false])
        XCTAssertEqual(YapMomentScope.whileLocked.ordered(moments, calendar: .current), moments.prefix(2).map(\.id))
    }

    // MARK: - Privacy Lock Over an Import

    /// A session folder with a store behind it, and the lock as it is saved.
    @MainActor
    private final class Import {
        var isLocked = false
        var onDisk: [String]
        var began: [UUID] = [], kept: [UUID] = []
        var handedBack = 0
        /// Runs in the middle of each reading, as another process or a switch in Settings would.
        var whileReading: (Import) -> Void = { _ in }
        /// Runs as a file that is in is deleted.
        var whileRemoving: (Import) -> Void = { _ in }
        private(set) var intake: YapLockedCaptureIntake!

        init(_ files: [YapLockedCaptureFile]) {
            onDisk = files.map(\.fileName)
            intake = YapLockedCaptureIntake(
                mayImport: { [unowned self] in !self.isLocked },
                listing: { [unowned self] _ in self.onDisk },
                take: { [unowned self] _, file in await self.take(file) },
                remove: { [unowned self] url in
                    self.onDisk.removeAll { $0 == url.lastPathComponent }
                    self.whileRemoving(self)
                },
                handBack: { [unowned self] _ in self.handedBack += 1 }
            )
        }

        /// As the app does: asked before it is read, and again before it is kept.
        func take(_ file: YapLockedCaptureFile) async -> Bool {
            began.append(file.id)
            await Task.yield()
            whileReading(self)
            guard !isLocked else { return false }
            kept.append(file.id)
            return true
        }
    }

    private var three: [YapLockedCaptureFile] {
        (0..<3).map { YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken.addingTimeInterval(Double($0)), isClip: $0 == 1) }
    }

    @MainActor
    func testNothingComesInUnderPrivacyLockAndAllOfItOnceItIsOff() async {
        let files = three
        let rig = Import(files)
        let before = YapLockedCaptureIntake.takeClip
        defer { YapLockedCaptureIntake.takeClip = before }
        YapLockedCaptureIntake.takeClip = { _, file in await rig.take(file) }

        rig.isLocked = true
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.began, [], "not even read")
        XCTAssertEqual(rig.onDisk, files.map(\.fileName))
        XCTAssertEqual(rig.handedBack, 0, "iOS deletes a folder that is handed back")
        XCTAssertFalse(rig.intake.isImporting(folder))

        rig.isLocked = false
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.kept, files.map(\.id))
        XCTAssertEqual(rig.onDisk, [])
        XCTAssertEqual(rig.handedBack, 1)
    }

    @MainActor
    func testALockThatComesOnMidwayKeepsTheRestInTheirFolder() async {
        let files = three
        let rig = Import(files)
        let before = YapLockedCaptureIntake.takeClip
        defer { YapLockedCaptureIntake.takeClip = before }
        YapLockedCaptureIntake.takeClip = { _, file in await rig.take(file) }

        // While the second, a clip, is being read.
        rig.whileReading = { if $0.began.count == 2 { $0.isLocked = true } }
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.kept, [files[0].id])
        XCTAssertEqual(rig.began, files.prefix(2).map(\.id), "the third is not opened")
        XCTAssertEqual(rig.onDisk, files.suffix(2).map(\.fileName))
        XCTAssertEqual(rig.handedBack, 0)

        rig.isLocked = false
        rig.whileReading = { _ in }
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.kept, files.map(\.id), "each once")
        XCTAssertEqual(rig.handedBack, 1)
    }

    @MainActor
    func testALockThatComesOnAfterTheLastOneStillGivesTheFolderBackLater() async {
        let file = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken)
        let rig = Import([file])
        rig.whileRemoving = { $0.isLocked = true }
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.kept, [file.id])
        XCTAssertEqual(rig.handedBack, 0)
        rig.isLocked = false
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.kept, [file.id])
        XCTAssertEqual(rig.handedBack, 1)
    }

    /// The app asks the saved settings at every door, and comes back for what waited.
    func testTheAppAsksForTheLockBeforeAndAfterItReadsAPhoto() throws {
        let importer = try code("Yap/Services/YapLockedCaptureImporter.swift")
        XCTAssertTrue(importer.contains("mayImport: { !YapVisualCaptureService.shared.isLockedNow() },"))
        let locked = "!YapVisualCaptureService.shared.isLockedNow() else { return"
        try assertInOrder(["take: { url, file in", "guard \(locked) false }", "Self.read(url, file)", "guard let data, \(locked) false }", ".capture("], in: importer)
        try assertInOrder(["func importPending() async {", "guard \(locked) }", "sessionContentURLs"], in: importer)
        try assertInOrder(["private func importSession(at directory: URL) async {", "guard \(locked) }", "intake.importSession("], in: importer)

        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        try assertInOrder([
            "        undoFor: TimeInterval? = nil\n    ) async -> YapVisualMoment? {\n        guard !isLockedNow() else { return nil }",
            "await Self.prepare(photoData", "guard !isLockedNow() else {\n            abandonPhotoSave(photoSave)", "return nil", "store.addVisualMoment("
        ], in: service)
        try assertInOrder([
            "private func takeIn(lockedClip url: URL", "guard !isLockedNow(), let permit = lookPermit() else { return false }", "copyItem(at: url", "permit: permit"
        ], in: service)
        try assertInOrder([".map { $0 || $1 }", ".filter { !$0 }", "YapLockedCameraHandoff.importPending()"], in: service)
        try assertInOrder(["if phase == .active {", "YapLockedCameraHandoff.importPending()", "if phase != .active {"], in: code("Yap/YapApp.swift"))
    }

    /// One behind Face ID does not say where it is from, in the pager no more than in the grid.
    func testTheViewerOfThoseTakenWhileLockedLeavesOutTheOnesBehindFaceID() {
        let (locked, others) = moments()
        let ordered = YapMomentScope.whileLocked.ordered(locked + others, calendar: .current)
        XCTAssertEqual(ordered, locked.reversed().map(\.id))
        XCTAssertEqual(YapMomentScope.all.ordered(locked + others, calendar: .current).count, 4, "it is in All Photos still, covered")
    }

    /// The app's side of the same: a photo and a clip, each with what its name says.
    func testTheAppPassesOnWhatTheNameSays() throws {
        let importer = try code("Yap/Services/YapLockedCaptureImporter.swift")
        for part in [
            "capturedWhileLocked: file.capturedWhileLocked", "flattensPage: file.setup.isDocument ? true : nil",
            "isNatural: file.setup.isNatural && !YapFilmRecipe.isBypassed(kind: file.kind", "ratio: file.setup.ratio, viewport: file.setup.viewport",
            "YapFilmDeveloper.develop(data, order) } ?? data", "YapVisualCaptureService.shared.describeCamera(in: &context)"
        ] {
            XCTAssertTrue(importer.contains(part), part)
        }
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertEqual(service.components(separatedBy: "capturedWhileLocked: capturedWhileLocked").count - 1, 2, "a photo and a clip")
        XCTAssertTrue(service.contains("look: file.shutterLook, capturedWhileLocked: file.capturedWhileLocked,"))
        // Told again whenever any of it changes, with the lock read from the saved settings.
        for part in [
            "context.isPrivacyLocked = isLockedNow()", "AnyHashable($0.cameraTheme), AnyHashable($0.hardwareDeckStyle), AnyHashable($0.privacyLockEnabled)",
            ".combineLatest($isPrivacyLocked)", "YapLockedCameraHandoff.publishContext(meetingId: app?.activeMeeting?.id)"
        ] {
            XCTAssertTrue(service.contains(part), part)
        }
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains(".onChange(of: craft.isNatural) { visual.cameraChanged() }"))
        XCTAssertTrue(camera.contains(".onChange(of: craft.ratio) { visual.cameraChanged() }"))
        XCTAssertTrue(try code("Yap/Views/YapMomentInspector.swift").contains("if moment.capturedWhileLocked {"))
    }

    // MARK: - The Extension

    func testItIsOffUntilYapHasSaidThatPrivacyLockIsNot() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(camera.contains("private var isShut = true"), "nobody has said so yet")
        XCTAssertTrue(camera.contains("func start() {\n        guard !isHeld else { return }"))
        XCTAssertEqual(camera.components(separatedBy: "camera.start()").count - 1, 1, "one way to start it")
        XCTAssertTrue(camera.contains("guard let context = said, !context.isPrivacyLocked else {"))
        XCTAssertTrue(camera.contains("guard !self.isHeld else { return }\n                self.session.startRunning()"))
        XCTAssertTrue(camera.contains("guard !refusesFiles else { return false }"), "nor is a photo written")
        XCTAssertTrue(camera.contains("guard isWhole, !self.refusesFiles,"), "nor a clip kept")
        // What was taken is out of sight in the same turn.
        try assertInOrder(["func hold(_ held: Bool) {", "isShut = held", "isPaused = false", "stop()", "forgetSession()", "status = .held"], in: camera)
        let forget = try XCTUnwrap(camera.range(of: "private func forgetSession() {"))
        let forgotten = camera[forget.upperBound...].prefix(220)
        for gone in ["lastSaved = nil", "latestThumbnail = nil", "captures = []", "savedCount = 0", "lastSaveFailed = false"] {
            XCTAssertTrue(forgotten.contains(gone), gone)
        }
        XCTAssertTrue(camera.contains("if hasCamera, camera.savedCount > 0 { savedCount }"))
        XCTAssertTrue(camera.contains("} else if camera.lastSaveFailed, hasCamera {"))
    }

    /// Privacy Lock can be turned on while the camera is away, so it comes back shut, and only the
    /// newest answer opens it.
    func testLeavingItShutsItUntilYapHasBeenAskedAgain() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        try assertInOrder(["func pause() {", "isShut = true", "stop()", "forgetSession()"], in: camera)
        try assertInOrder(["case .active:", "readAgain()", "case .background:", "adoption?.cancel()", "clearScreen()", "camera.pause()"], in: camera)
        try assertInOrder(["private func readAgain() {", "adoption?.cancel()", "adoption = Task { await adoptAppContext() }"], in: camera)
        XCTAssertEqual(camera.components(separatedBy: "await adoptAppContext()").count - 1, 1, "no other way to ask")
        try assertInOrder([
            "private func adoptAppContext() async {", "await readContext()", "guard !Task.isCancelled else { return }", "camera.hold(true)",
            "guard scenePhase != .background else { return }", "camera.hold(false)", "camera.start()"
        ], in: camera)
        XCTAssertEqual(camera.components(separatedBy: "camera.hold(false)").count - 1, 1)
        XCTAssertTrue(camera.contains("guard let self, !self.isHeld, self.status != status else { return }"), "nor does a late word that it runs")
    }

    func testScanAndPagesTakePhotosOnlyHoweverTheyAreAsked() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(camera.contains("recordHandsFree: { if mode == .snap, isOperable, !camera.isRecording {"))
        XCTAssertTrue(camera.contains("guard mode == .snap || press.isLocked else { return }"))
    }

    func testAKeyThatIsToBeStillIsStillWhenHeldToo() throws {
        let deck = try code("Yap/Views/YapDeckKit.swift")
        XCTAssertTrue(deck.contains("if key.hasHaptics { YapHaptics.medium() }"))
        XCTAssertEqual(deck.components(separatedBy: "YapHaptics.").count, deck.components(separatedBy: "if key.hasHaptics { YapHaptics.").count)
    }

    /// It has the one folder iOS lends it, and no way to anything else of Yap's.
    func testItShowsNothingButWhatWasJustTakenInIt() throws {
        for file in ["YapLockedCameraCaptureExtension.swift", "YapLockedCameraPieces.swift"] {
            let text = try code("YapLockedCameraCapture/\(file)")
            for other in [
                "YapSharedStore", "group.com.yap", "UserDefaults", "containerURL", "loadVisualMoments", "YapVisualMoment(", "YapVisualImageLoader",
                "YapTranscriptTurn", "YapMeetingSession", "URLSession", "PHPhotoLibrary", "AVPlayer", "AVAudioSession", "UIPasteboard"
            ] {
                XCTAssertFalse(text.contains(other), "\(other) in \(file)")
            }
        }
        let screen = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(screen.contains("last: nil,\n            sampleLast: camera.latestThumbnail,"))
        XCTAssertTrue(screen.contains("theme: theme,\n            deck: YapDeck(camera: theme, base: YapDeck(hardware)),"))
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("YapLockedCameraCapture").path)
        XCTAssertEqual(onDisk.filter { $0.hasSuffix(".swift") }.count, 2, "every file there is looked at here")
    }

    /// What it shares with the app is only drawn. None of it may reach the app's stores.
    func testTheFilesItSharesWithTheAppNameNothingOfTheApps() throws {
        for file in [
            "YapDeckKit", "YapCameraDecks", "YapCameraThemeKit", "YapCameraPlateDeck", "YapCameraLightMeterDeck", "YapCameraGridDeck",
            "YapCameraGlassDeck", "YapCameraDataBackDeck", "YapCameraHeritageDeck", "YapCameraReelDeck", "YapFramelineMatte", "YapCameraCraftStrip"
        ] {
            let text = try code("Yap/Views/\(file).swift")
            for other in ["YapAppModel", "YapVisualCaptureService", "YapSharedStore", "UIApplication.shared", "UserDefaults", "@AppStorage", "yapLog("] {
                XCTAssertFalse(text.contains(other), "\(other) in \(file)")
            }
            let imports = Set(text.components(separatedBy: "\n").filter { $0.hasPrefix("import ") })
            XCTAssertTrue(imports.isSubset(of: ["import Observation", "import SwiftUI", "import UIKit", "import YapCore"]), file)
        }
    }

    func testAClipThereIsSilentAndSaysWhy() {
        let sound = YapClipSound.lockedCamera(isMeetingActive: false)
        XCTAssertFalse(sound.hasSound)
        XCTAssertFalse(sound.canToggle)
        XCTAssertNotNil(sound.label)
        XCTAssertEqual(YapClipSound.lockedCamera(isMeetingActive: true).label, YapClipSound.meetingLabel)
    }

    func testTheZoomReadsAsItsStopAndBetweenStopsAsItIs() {
        let setup = YapCameraZoomSetup(hasUltraWide: true, switchOverZoomFactors: [2, 10], minZoom: 1, maxZoom: 189)
        XCTAssertEqual(setup.options.map { setup.displayFactor(forRawZoom: $0.rawZoomFactor) }, setup.options.map(\.displayFactor))
        XCTAssertEqual(setup.displayFactor(forRawZoom: 3), 1.5, accuracy: 0.001)
        XCTAssertEqual(YapCameraZoomSetup.none.displayFactor(forRawZoom: 4), 1)
    }

    // MARK: - Finding Them

    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func engine(_ lock: Lock, holding moments: [YapVisualMoment]) -> YapGlobalSearchEngine {
        let engine = YapGlobalSearchEngine(folder: folder, isPrivacyLocked: { lock.isOn })
        engine.update(.visuals) { YapSearchIndexer.visuals(moments) }
        engine.settle()
        return engine
    }

    private func ids(_ request: YapSearchRequest, in engine: YapGlobalSearchEngine) async -> [UUID?]? {
        guard case .found(let results) = await engine.search(request, ticket: engine.begin(.everything)) else { return nil }
        return results.hits.map(\.itemUUID)
    }

    private func moments() -> (locked: [YapVisualMoment], others: [YapVisualMoment]) {
        let locked = [
            YapVisualMoment(capturedAt: taken, kind: .ambientPhoto, capturedWhileLocked: true),
            YapVisualMoment(capturedAt: taken.addingTimeInterval(-90_000), kind: .whiteboard, ocrText: "Budget 42K", capturedWhileLocked: true)
        ]
        var faceID = YapVisualMoment(capturedAt: taken, kind: .ambientPhoto, capturedWhileLocked: true)
        faceID.protection = YapVisualProtection(isLocked: true)
        return (locked, [YapVisualMoment(capturedAt: taken.addingTimeInterval(60), kind: .slide, ocrText: "Budget next year"), faceID])
    }

    func testTheyAreFoundByWhatTheyAre() async throws {
        let (locked, others) = moments()
        let engine = engine(Lock(), holding: locked + others)
        defer { engine.setLocked(true) }
        for words in ["locked", "lock screen", "Lockscreen", "captured while locked", "taken while locked", "lock"] {
            let everything = await ids(.everything(words), in: engine)
            XCTAssertEqual(Set(try XCTUnwrap(everything)), Set(locked.map(\.id)), words)
            let timeline = await ids(.timeline(words), in: engine)
            XCTAssertEqual(timeline, locked.map(\.id), "\(words), newest first")
        }
        let words = await ids(.everything("budget"), in: engine)
        XCTAssertEqual(words?.count, 2)
        let both = await ids(.everything("budget locked"), in: engine)
        XCTAssertEqual(both, [locked[1].id])
    }

    func testTheChipListsThemAllBeforeAnythingIsTyped() async throws {
        let (locked, others) = moments()
        let engine = engine(Lock(), holding: locked + others)
        defer { engine.setLocked(true) }
        for request in [YapSearchRequest.everything("", scope: .whileLocked), .timeline("  ", scope: .whileLocked)] {
            guard case .found(let results) = await engine.search(request, ticket: engine.begin(.everything)) else { return XCTFail("no answer") }
            XCTAssertEqual(results.hits.map(\.itemUUID), locked.map(\.id), "newest first, and none that is behind Face ID")
            XCTAssertTrue(results.hits.allSatisfy(\.capturedWhileLocked))
            XCTAssertEqual(results.totals, [.visuals: 2])
            XCTAssertFalse(results.isCut)
        }
        let narrowed = await ids(.everything("budget", scope: .whileLocked), in: engine)
        XCTAssertEqual(narrowed, [locked[1].id])
        let unscoped = await ids(.everything("", scope: .visuals), in: engine)
        XCTAssertEqual(unscoped, [], "no other chip lists anything without words")
        XCTAssertTrue(YapSearchScope.everything.contains(.whileLocked) && YapSearchScope.timeline.contains(.whileLocked))
        XCTAssertEqual(YapSearchScope(.visuals), .visuals)
    }

    func testMoreOfThemThanFitIsSaidSo() async throws {
        let many = (0..<70).map { YapVisualMoment(capturedAt: taken.addingTimeInterval(-Double($0) * 60), kind: .ambientPhoto, capturedWhileLocked: true) }
        let engine = engine(Lock(), holding: many)
        defer { engine.setLocked(true) }
        guard case .found(let results) = await engine.search(.everything("", scope: .whileLocked), ticket: engine.begin(.everything)) else { return XCTFail("no answer") }
        XCTAssertEqual(results.hits.map(\.itemUUID), many.prefix(60).map(\.id))
        XCTAssertEqual(results.totals, [.visuals: 70])
        XCTAssertTrue(results.isCut)
    }

    func testUnderPrivacyLockNoneOfThemIsFound() async throws {
        let lock = Lock()
        let (locked, _) = moments()
        let engine = engine(lock, holding: locked)
        lock.isOn = true
        for request in [YapSearchRequest.everything("locked"), .everything("", scope: .whileLocked), .timeline("", scope: .whileLocked)] {
            let response = await engine.search(request, ticket: engine.begin(.everything))
            XCTAssertEqual(response, .locked)
        }
        engine.setLocked(true)
        XCTAssertFalse(engine.isOpen)
    }

    @MainActor
    func testTheBoardListsThemWithoutWordsAndForgetsThemAtOnceWhenTheLockComesOn() async throws {
        let lock = Lock()
        let (locked, others) = moments()
        let engine = engine(lock, holding: locked + others)
        defer { engine.setLocked(true) }
        let board = YapSearchBoard(channel: .everything, engine: engine, isLocked: { lock.isOn }) { .everything($0, scope: $1) }
        var hasFoundLock = false
        board.onLockFound = { hasFoundLock = true }
        XCTAssertFalse(board.isAsking)
        board.show(.whileLocked)
        XCTAssertTrue(board.isAsking)
        await board.settle()
        XCTAssertEqual(board.results?.hits.map(\.itemUUID), locked.map(\.id))
        XCTAssertTrue(board.isAnswered)

        board.show(.visuals)
        XCTAssertNil(board.results, "another chip has nothing to show without words")
        board.show(.whileLocked)
        await board.settle()
        XCTAssertNotNil(board.results)

        lock.isOn = true
        board.refresh()
        XCTAssertNil(board.results)
        XCTAssertEqual(board.scope, .all)
        XCTAssertTrue(hasFoundLock)
        board.show(.whileLocked)
        await board.settle()
        XCTAssertNil(board.results)
    }

    /// An index from the build before has no such column. It is made again, and asked to be filled.
    func testAnIndexFromTheBuildBeforeIsMadeAgain() async throws {
        let (locked, _) = moments()
        let url = folder.appendingPathComponent("global-search.sqlite")
        do {
            let old = try YapSearchDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            try old.execute("CREATE TABLE search_items (rowid INTEGER PRIMARY KEY, uid TEXT); PRAGMA user_version = 1;")
            old.close()
        }
        let rebuilt = expectation(description: "asks for everything again")
        rebuilt.assertForOverFulfill = false
        let engine = YapGlobalSearchEngine(folder: folder, isPrivacyLocked: { false })
        engine.observe(changed: {}, rebuilt: { rebuilt.fulfill() })
        engine.update(.visuals) { YapSearchIndexer.visuals(locked) }
        engine.settle()
        await fulfillment(of: [rebuilt], timeout: 20)
        engine.update(.visuals) { YapSearchIndexer.visuals(locked) }
        engine.settle()
        let found = await ids(.everything("", scope: .whileLocked), in: engine)
        XCTAssertEqual(found, locked.map(\.id))
        engine.setLocked(true)
    }

    // MARK: - Helpers

    /// Each part after the one before it.
    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) throws {
        var rest = text[...]
        for part in parts {
            guard let found = rest.range(of: part) else { return XCTFail("\(part) is missing, or too early", line: line) }
            rest = rest[found.upperBound...]
        }
    }

    private var ios: URL {
        (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    }

    /// The source without its comments.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
