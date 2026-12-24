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
            "guard !isAway else { return }", "camera.hold(false)", "camera.start()"
        ], in: camera)
        XCTAssertFalse(camera.contains("guard scenePhase != .background"), "what the scene is said to be now is not asked")
        XCTAssertEqual(camera.components(separatedBy: "camera.hold(false)").count - 1, 1)
        XCTAssertTrue(camera.contains("guard let self, !self.isHeld, self.status != status else { return }"), "nor does a late word that it runs")
    }

    // MARK: - The Gate

    private let open = YapCameraCaptureContext(isPrivacyLocked: false)
    private let shut = YapCameraCaptureContext(isPrivacyLocked: true)

    func testTheGateIsCheckingOnlyUntilItsReadComesBack() {
        var gate = YapLockedCameraGate()
        XCTAssertEqual(gate.phase, .checking)
        XCTAssertFalse(gate.isAway)
        let ticket = gate.begin()
        XCTAssertTrue(gate.isReading)
        XCTAssertEqual(gate.phase, .checking)
        XCTAssertTrue(gate.settle(ticket, .answered(open)))
        XCTAssertEqual(gate.phase, .open)
        XCTAssertFalse(gate.isReading)
    }

    func testNoWordInTimeIsNoWord() {
        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), .timedOut))
        XCTAssertEqual(gate.phase, .unknown)
    }

    func testNoWordAtAllIsNoWord() {
        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), .none))
        XCTAssertEqual(gate.phase, .unknown)
        XCTAssertNil(YapLockedCameraGate.Reading.none.context)
        XCTAssertNil(YapLockedCameraGate.Reading.timedOut.context)
        XCTAssertNil(YapLockedCameraGate.Reading.cancelled.context)
    }

    func testPrivacyLockShutsIt() {
        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), .answered(shut)))
        XCTAssertEqual(gate.phase, .locked)
        // And one that says nothing of the lock is one that has it on.
        XCTAssertTrue(gate.settle(gate.begin(), .answered(YapCameraCaptureContext())))
        XCTAssertEqual(gate.phase, .locked)
    }

    /// An older read's answer must not open what a newer one shut, or is still to decide.
    func testALateAnswerToAnOlderReadIsDropped() {
        var gate = YapLockedCameraGate()
        let first = gate.begin()
        let second = gate.begin()
        XCTAssertFalse(gate.settle(first, .answered(open)))
        XCTAssertEqual(gate.phase, .checking, "the newer read is still out")
        XCTAssertTrue(gate.settle(second, .answered(shut)))
        XCTAssertEqual(gate.phase, .locked)
        XCTAssertFalse(gate.settle(first, .answered(open)))
        XCTAssertFalse(gate.settle(second, .answered(open)), "nor the same answer twice")
        XCTAssertEqual(gate.phase, .locked)
        XCTAssertFalse(gate.settle(99, .answered(open)), "nor one nobody asked for")
        XCTAssertEqual(gate.phase, .locked)
    }

    /// A read that is given up with none after it ends in no word, never in waiting.
    func testAReadThatIsGivenUpLeavesNoWaitingBehind() {
        var gate = YapLockedCameraGate()
        let ticket = gate.begin()
        gate.cancel()
        XCTAssertEqual(gate.phase, .unknown)
        XCTAssertFalse(gate.isReading)
        XCTAssertFalse(gate.settle(ticket, .answered(open)), "its answer is late")
        XCTAssertEqual(gate.phase, .unknown)
        XCTAssertTrue(gate.settle(gate.begin(), .cancelled))
        XCTAssertEqual(gate.phase, .unknown)
    }

    func testAnOpenCameraStaysOpenWhileItIsAskedAgainAndShutsOnWhatItHears() {
        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), .answered(open)))
        let again = gate.begin()
        XCTAssertEqual(gate.phase, .open, "Control Centre was pulled down and let go of")
        XCTAssertTrue(gate.settle(again, .answered(shut)))
        XCTAssertEqual(gate.phase, .locked)
        XCTAssertEqual(gate.begin(), again + 1)
        XCTAssertEqual(gate.phase, .checking, "and one that is shut is not said to be while it is asked")
    }

    /// The camera is back as soon as it is seen to be anything but in the background, and asks then.
    func testBackFromTheBackgroundItAsksAgainWithoutBeingSaidToBeActive() {
        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), .answered(open)))
        XCTAssertFalse(gate.comeBack(), "it was never away: becoming inactive asks nothing")

        let unanswered = gate.begin()
        gate.leave()
        XCTAssertTrue(gate.isAway)
        XCTAssertEqual(gate.phase, .unknown, "Privacy Lock can be turned on from there")
        XCTAssertFalse(gate.settle(unanswered, .answered(open)), "an answer that comes while it is away opens nothing")
        XCTAssertEqual(gate.phase, .unknown)

        // `.inactive`, and no `.active` after it.
        XCTAssertTrue(gate.comeBack())
        XCTAssertFalse(gate.isAway)
        let ticket = gate.begin()
        XCTAssertEqual(gate.phase, .checking)
        XCTAssertFalse(gate.comeBack(), "and once is enough")
        XCTAssertTrue(gate.settle(ticket, .answered(open)))
        XCTAssertEqual(gate.phase, .open)

        let camera = try? code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertNotNil(camera)
        XCTAssertNoThrow(try assertInOrder([
            "case .background:", "gate.leave()", "default:", "let wasAway = gate.comeBack()", "if wasAway { readAgain() }"
        ], in: camera ?? ""))
        XCTAssertTrue(camera?.contains("private var isAway: Bool { gate.isAway }") == true)
    }

    /// An answer that arrives while the camera is away, to a read begun while it was, opens nothing.
    func testNothingOpensWhileTheCameraIsAway() {
        var gate = YapLockedCameraGate()
        gate.leave()
        let ticket = gate.begin()
        XCTAssertEqual(gate.phase, .unknown, "nor is it said to be on its way")
        XCTAssertFalse(gate.settle(ticket, .answered(open)))
        XCTAssertEqual(gate.phase, .unknown)
        XCTAssertTrue(gate.isAway)
    }

    /// Everything the screen can be told, in every order: it is never left waiting for a read that
    /// is not out, never open while away, and only ever open on Yap's own word that the lock is off.
    func testNoOrderOfEventsLeavesItChecking() {
        enum Event: CaseIterable {
            case begin, saysOpen, saysLocked, saysNothing, runsOutOfTime, late, givenUp, leave, inactive, active
        }
        /// The screen, as it drives the gate.
        struct Screen {
            var gate = YapLockedCameraGate()
            /// The read that is out, which `YapLockedCameraGate.read` always brings back.
            var out: Int?
            /// What the gate last took for an answer.
            var taken: YapLockedCameraGate.Reading?

            mutating func begin() { out = gate.begin() }

            mutating func answer(_ reading: YapLockedCameraGate.Reading) {
                guard let ticket = out else { return }
                out = nil
                if gate.settle(ticket, reading) { taken = reading }
            }

            mutating func take(_ event: Event, open: YapCameraCaptureContext, shut: YapCameraCaptureContext) {
                switch event {
                case .begin: begin()
                case .saysOpen: answer(.answered(open))
                case .saysLocked: answer(.answered(shut))
                case .saysNothing: answer(.none)
                case .runsOutOfTime: answer(.timedOut)
                case .late:
                    // The read before the newest is never the one waited for.
                    let before = gate
                    XCTAssertFalse(gate.settle(gate.ticket - 1, .answered(open)))
                    XCTAssertEqual(gate, before)
                case .givenUp:
                    gate.cancel()
                    out = nil
                case .leave:
                    gate.leave()
                    out = nil
                case .inactive:
                    if gate.comeBack() { begin() }
                case .active:
                    gate.comeBack()
                    begin()
                }
            }
        }

        var orders = 0
        func walk(_ screen: Screen, depth: Int, path: [Event]) {
            let gate = screen.gate
            if gate.phase == .checking {
                XCTAssertTrue(gate.isReading, "\(path)")
                XCTAssertEqual(screen.out, gate.ticket, "waiting for a read that is not out: \(path)")
            }
            if gate.isAway { XCTAssertEqual(gate.phase, .unknown, "\(path)") }
            if gate.phase == .open {
                XCTAssertFalse(gate.isAway, "\(path)")
                XCTAssertEqual(screen.taken, .answered(open), "\(path)")
            }
            // And whatever the read that is out comes to, that is the end of the waiting.
            if let ticket = screen.out, gate.phase == .checking {
                for reading in [YapLockedCameraGate.Reading.answered(open), .answered(shut), .none, .timedOut, .cancelled] {
                    var end = gate
                    _ = end.settle(ticket, reading)
                    XCTAssertNotEqual(end.phase, .checking, "\(path) then \(reading)")
                }
            }
            guard depth > 0 else {
                orders += 1
                return
            }
            for event in Event.allCases {
                var next = screen
                next.take(event, open: open, shut: shut)
                walk(next, depth: depth - 1, path: path + [event])
            }
        }
        // As the screen comes up it asks, before anything else can happen to it.
        var screen = Screen()
        screen.begin()
        walk(screen, depth: 5, path: [])
        XCTAssertEqual(orders, 100_000)
    }

    // MARK: - The Bounded Read

    /// Never comes back, whatever it is told.
    private static let silence: @Sendable () async -> YapCameraCaptureContext? = {
        await withUnsafeContinuation { (_: UnsafeContinuation<YapCameraCaptureContext?, Never>) in }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var now: Int { lock.withLock { value } }
    }

    func testTheWaitForYapsWordIsUnderFourAndAHalfSeconds() {
        let longest = YapLockedCameraGate.readTimeout * 2 + YapLockedCameraGate.retryPause
        XCTAssertEqual(YapLockedCameraGate.readTimeout, .seconds(2))
        XCTAssertEqual(longest, .milliseconds(4_300))
        XCTAssertEqual(YapLockedCameraGate.spinnerDelay, .milliseconds(250))
        XCTAssertEqual(YapLockedCameraGate.startTimeout, .seconds(4))
    }

    func testAWordThatNeverComesIsGivenUpOnAfterTwoTries() async {
        let tries = Count()
        let started = ContinuousClock.now
        let reading = await YapLockedCameraGate.read(timeout: .milliseconds(120), retryPause: .milliseconds(30)) {
            _ = tries.next()
            return await Self.silence()
        }
        let took = ContinuousClock.now - started
        XCTAssertEqual(reading, .timedOut)
        XCTAssertEqual(tries.now, 2, "once more, and no more")
        XCTAssertGreaterThanOrEqual(took, .milliseconds(270))
        XCTAssertLessThan(took, .seconds(5), "under load too")

        var gate = YapLockedCameraGate()
        XCTAssertTrue(gate.settle(gate.begin(), reading))
        XCTAssertEqual(gate.phase, .unknown)
    }

    func testTheSecondTryMayAnswer() async {
        let tries = Count()
        let reading = await YapLockedCameraGate.read(timeout: .milliseconds(120), retryPause: .milliseconds(10)) { [open] in
            tries.next() == 1 ? await Self.silence() : open
        }
        XCTAssertEqual(reading, .answered(open))
        XCTAssertEqual(tries.now, 2)
    }

    func testNoWordIsAskedForOnceMoreAndThenTaken() async {
        let tries = Count()
        let none = await YapLockedCameraGate.read(timeout: .seconds(5)) {
            _ = tries.next()
            return nil
        }
        XCTAssertEqual(none, .none)
        XCTAssertEqual(tries.now, 2)

        let answered = Count()
        let reading = await YapLockedCameraGate.read(timeout: .seconds(5)) { [shut] in
            _ = answered.next()
            return shut
        }
        XCTAssertEqual(reading, .answered(shut))
        XCTAssertEqual(answered.now, 1, "an answer is not asked for again")
    }

    /// Whoever asked has gone: the read comes back at once, and says so.
    func testAReadThatIsCancelledComesBackAtOnce() async {
        let asking = Task { await YapLockedCameraGate.read(timeout: .seconds(30), Self.silence) }
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        asking.cancel()
        let reading = await asking.value
        XCTAssertEqual(reading, .cancelled)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))

        let never = Task { () -> YapLockedCameraGate.Reading in
            withUnsafeCurrentTask { $0?.cancel() }
            return await YapLockedCameraGate.read(timeout: .seconds(30)) { [open] in open }
        }
        let unasked = await never.value
        XCTAssertEqual(unasked, .cancelled, "cancelled before it began, it does not ask")
    }

    // MARK: - The Breadcrumb

    func testABreadcrumbsNameIsItsNumberAndNothingElseIsOne() {
        XCTAssertEqual(YapLockedCameraBreadcrumb.fileName(1), "yap-diag-1.json")
        for number in [1, 7, 42, 999_999] {
            XCTAssertEqual(YapLockedCameraBreadcrumb.number(ofFileName: YapLockedCameraBreadcrumb.fileName(number)), number)
        }
        for other in [
            "yap-diag-.json", "yap-diag-0.json", "yap-diag-03.json", "yap-diag--1.json", "yap-diag-1234567.json", "yap-diag-1.json.tmp",
            "yap-diag-1.JSON", "yap-diag-1", "yap-diag-٣.json", "yap-diag-1 .json", "yap-diag-1e3.json", "yap-diag-+1.json", "yap-diag.json",
            "a-yap-diag-1.json", "../yap-diag-1.json", "yap-diag-1/2.json", "", ".json", YapLockedCaptureFile(kind: .slide).fileName
        ] {
            XCTAssertNil(YapLockedCameraBreadcrumb.number(ofFileName: other), other)
        }
        // And one is never taken for a photo.
        XCTAssertNil(YapLockedCaptureFile(fileName: YapLockedCameraBreadcrumb.fileName(3)))
        XCTAssertEqual(YapLockedCaptureFile.photos(inDirectoryListing: ["yap-diag-3.json"]), [])
    }

    func testAFolderKeepsAFewBreadcrumbsAndNumbersTheNextAfterTheLast() {
        let photo = YapLockedCaptureFile(kind: .slide).fileName
        XCTAssertEqual(YapLockedCameraBreadcrumb.nextNumber(inDirectoryListing: []), 1)
        XCTAssertEqual(YapLockedCameraBreadcrumb.nextNumber(inDirectoryListing: [photo, "yap-diag-2.json", "yap-diag-11.json", "yap-diag-x.json"]), 12)
        XCTAssertEqual(YapLockedCameraBreadcrumb.nextNumber(inDirectoryListing: ["yap-diag-999999.json"]), 1, "it starts over, and stays a name")
        XCTAssertEqual(
            YapLockedCameraBreadcrumb.names(inDirectoryListing: ["yap-diag-10.json", photo, "yap-diag-9.json", "notes.txt"]),
            ["yap-diag-9.json", "yap-diag-10.json"], "oldest first, by number")
        let many = (1...12).map(YapLockedCameraBreadcrumb.fileName)
        let outdated = YapLockedCameraBreadcrumb.outdated(inDirectoryListing: many.shuffled() + [photo])
        XCTAssertEqual(outdated, Array(many.prefix(5)), "room for one more, and never a photo")
        XCTAssertEqual(many.count - outdated.count + 1, YapLockedCameraBreadcrumb.kept)
        XCTAssertEqual(YapLockedCameraBreadcrumb.outdated(inDirectoryListing: Array(many.prefix(7))), [])
    }

    private var fullest: YapLockedCameraBreadcrumb {
        var crumb = YapLockedCameraBreadcrumb()
        crumb.phase = .checking
        crumb.read = .cancelled
        crumb.camera = .unavailable
        crumb.access = .notDetermined
        crumb.scene = .background
        (crumb.reads, crumb.leaves, crumb.stalls) = (.max, .max, .max)
        (crumb.readMilliseconds, crumb.cameraMilliseconds, crumb.upMilliseconds) = (.max, .max, .max)
        return crumb
    }

    func testABreadcrumbIsSmallHoweverTheLaunchWent() throws {
        XCTAssertEqual(YapLockedCameraBreadcrumb.maximumBytes, 512)
        let largest = try XCTUnwrap(fullest.data)
        XCTAssertLessThanOrEqual(largest.count, 256, "with room to grow")
        for phase in YapLockedCameraGate.Phase.allCases {
            for read in YapLockedCameraBreadcrumb.Read.allCases {
                for camera in YapLockedCameraBreadcrumb.Camera.allCases {
                    for access in YapLockedCameraBreadcrumb.Access.allCases {
                        for scene in YapLockedCameraBreadcrumb.Scene.allCases {
                            var crumb = fullest
                            (crumb.phase, crumb.read, crumb.camera, crumb.access, crumb.scene) = (phase, read, camera, access, scene)
                            let data = try XCTUnwrap(crumb.data)
                            XCTAssertLessThanOrEqual(data.count, largest.count + 16)
                            XCTAssertLessThanOrEqual(data.count, YapLockedCameraBreadcrumb.maximumBytes)
                        }
                    }
                }
            }
        }
    }

    func testABreadcrumbReadsBackAsItWasWritten() throws {
        var crumb = YapLockedCameraBreadcrumb()
        crumb.phase = .unknown
        crumb.read = .timedOut
        crumb.reads = 2
        crumb.readMilliseconds = 4_312
        crumb.camera = .idle
        crumb.access = .authorized
        crumb.scene = .active
        crumb.leaves = 1
        crumb.stalls = 0
        crumb.upMilliseconds = 4_350
        XCTAssertEqual(YapLockedCameraBreadcrumb(data: try XCTUnwrap(crumb.data)), crumb)
        // Numbers past their bounds are written at them.
        let written = try XCTUnwrap(YapLockedCameraBreadcrumb(data: try XCTUnwrap(fullest.data)))
        XCTAssertEqual([written.reads, written.leaves, written.stalls], [9_999, 9_999, 9_999])
        XCTAssertEqual([written.readMilliseconds, written.cameraMilliseconds, written.upMilliseconds], [86_400_000, 86_400_000, 86_400_000])
        var negative = crumb
        negative.reads = -4
        XCTAssertEqual(YapLockedCameraBreadcrumb(data: try XCTUnwrap(negative.data))?.reads, 0)

        let url = folder.appendingPathComponent(YapLockedCameraBreadcrumb.fileName(1))
        try XCTUnwrap(crumb.data).write(to: url)
        XCTAssertEqual(YapLockedCameraBreadcrumb(contentsOf: url), crumb)
        XCTAssertNil(YapLockedCameraBreadcrumb(contentsOf: folder.appendingPathComponent("yap-diag-2.json")), "there is none")
    }

    /// Words from the lists and numbers. Nothing that names the user, a file or a meeting has a place.
    func testABreadcrumbHasNothingOfTheUsersInIt() throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(fullest.data)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["v", "phase", "read", "reads", "readMs", "camera", "cameraMs", "access", "scene", "leaves", "stalls", "upMs"])
        let words = Set(
            YapLockedCameraGate.Phase.allCases.map(\.rawValue) + YapLockedCameraBreadcrumb.Read.allCases.map(\.rawValue)
                + YapLockedCameraBreadcrumb.Camera.allCases.map(\.rawValue) + YapLockedCameraBreadcrumb.Access.allCases.map(\.rawValue)
                + YapLockedCameraBreadcrumb.Scene.allCases.map(\.rawValue))
        for (key, value) in object {
            if let word = value as? String {
                XCTAssertTrue(words.contains(word), "\(key): \(word)")
            } else {
                XCTAssertNotNil(value as? Int, key)
            }
        }
        for word in words {
            XCTAssertTrue(word.allSatisfy { $0.isASCII && $0.isLetter }, word)
            XCTAssertLessThanOrEqual(word.count, 13, word)
        }
    }

    /// What is in the file is not trusted: only the listed words and bounded numbers come out of it.
    func testAFileThatIsNotABreadcrumbSaysNothing() throws {
        func crumb(_ json: String) -> YapLockedCameraBreadcrumb? { YapLockedCameraBreadcrumb(data: Data(json.utf8)) }
        for odd in ["", "[]", "\"open\"", "7", "{}", #"{"phase":"ajar"}"#, #"{"phase":7}"#, #"{"phase":null}"#, #"{"Phase":"open"}"#, "{\"phase\":\"open\""] {
            XCTAssertNil(crumb(odd), odd)
        }
        // Too large by one byte, though it is otherwise one.
        let padded = #"{"phase":"open","pad":""# + String(repeating: "a", count: 512) + "\"}"
        XCTAssertNil(crumb(padded))
        let exact = #"{"phase":"open","pad":""# + String(repeating: "a", count: 512 - 25) + "\"}"
        XCTAssertEqual(exact.utf8.count, 512)
        XCTAssertNotNil(crumb(exact))
        let url = folder.appendingPathComponent("yap-diag-9.json")
        try Data(repeating: 0x20, count: 4_096).write(to: url)
        XCTAssertNil(YapLockedCameraBreadcrumb(contentsOf: url))

        // Words that are not on the lists, numbers that are not numbers, and a transcript somebody put in.
        let odd = try XCTUnwrap(crumb("""
            {"phase":"locked","read":"Dinner at eight","camera":"/var/mobile/photo.jpg","access":7,"scene":["active"],
             "reads":"3","readMs":-50,"cameraMs":1e12,"leaves":true,"stalls":2.4,"upMs":null,"transcript":"Dinner at eight","v":99}
            """))
        var expected = YapLockedCameraBreadcrumb()
        expected.phase = .locked
        expected.cameraMilliseconds = 86_400_000
        expected.stalls = 2
        XCTAssertEqual(odd, expected)
        let rewritten = try XCTUnwrap(String(data: try XCTUnwrap(odd.data), encoding: .utf8))
        for secret in ["Dinner", "photo.jpg", "/var", "transcript"] {
            XCTAssertFalse(rewritten.contains(secret), secret)
        }
    }

    /// A folder with only the camera's breadcrumb in it is as good as empty to the import.
    @MainActor
    func testTheImportLeavesBreadcrumbsAlone() async {
        var names = ["yap-diag-1.json", "yap-diag-2.json"]
        var handedBack = 0
        var passes: [YapLockedCaptureIntake.Pass] = []
        var removed: [String] = []
        let file = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken)
        let intake = YapLockedCaptureIntake(
            mayImport: { true }, listing: { _ in names }, take: { _, _ in true },
            remove: { url in
                removed.append(url.lastPathComponent)
                names.removeAll { $0 == url.lastPathComponent }
            },
            handBack: { _ in handedBack += 1 }, report: { passes.append($0) })
        await intake.importSession(at: folder)
        XCTAssertEqual(handedBack, 0, "as an empty folder is")
        XCTAssertEqual(passes, [])

        names.append(file.fileName)
        await intake.importSession(at: folder)
        XCTAssertEqual(removed, [file.fileName])
        XCTAssertEqual(passes, [YapLockedCaptureIntake.Pass(files: 1, imported: 1, failed: 0)])
        XCTAssertEqual(handedBack, 1)
        XCTAssertEqual(names, ["yap-diag-1.json", "yap-diag-2.json"], "they are the reporter's to delete")
    }

    // MARK: - The Screen and the Report

    /// The screen is the gate's: nothing is started, asked for or shown unless it is open.
    func testTheScreenIsDrawnFromTheGateAndStartsNothingUntilItIsOpen() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(camera.contains("@State private var gate = YapLockedCameraGate()"))
        try assertInOrder([
            "private var shown: Shown {", "switch gate.phase {", "case .checking: return .waiting",
            "case .locked: return .locked", "case .unknown: return .unknown", "case .open:", "if hasStalled { return .unavailable }"
        ], in: camera)
        XCTAssertTrue(camera.contains("private var hasCamera: Bool { shown == .camera }"))
        XCTAssertTrue(camera.contains("private var isOperable: Bool { hasCamera && camera.status == .running && !isOpeningApp && !isReviewing }"))
        // Yap's word is read with a bound, by its number, and only the gate's `open` goes on.
        try assertInOrder([
            "private func adoptAppContext() async {", "let ticket = gate.ticket", "await YapLockedCameraGate.read {", "await readContext()",
            "guard !Task.isCancelled else { return }", "guard gate.settle(ticket, reading) else { return }",
            "let said = gate.phase == .open ? reading.context : nil", "guard let context = said, !context.isPrivacyLocked else {", "camera.hold(true)",
            "guard !isAway else { return }", "camera.hold(false)", "camera.start()", "watchStart()"
        ], in: camera)
        try assertInOrder(["private func readAgain() {", "adoption?.cancel()", "gate.begin()", "adoption = Task { await adoptAppContext() }"], in: camera)
        // Every way a read is given up takes the gate with it, in the same turn.
        try assertInOrder(["case .background:", "adoption?.cancel()", "gate.leave()", "camera.pause()"], in: camera)
        try assertInOrder([".onDisappear {", "adoption?.cancel()", "gate.cancel()", "camera.stop()"], in: camera)
        XCTAssertEqual(camera.components(separatedBy: "adoption?.cancel()").count - 1, 3, "each of them is looked at above")

        // Leave to use the camera is read as the extension comes up, and asked for in one place: `start`,
        // which is not called before the gate is open.
        XCTAssertEqual(camera.components(separatedBy: "requestAccess(").count - 1, 1)
        try assertInOrder(["func start() {\n        guard !isHeld else { return }", "AVCaptureDevice.requestAccess(for: .video)", "func stop() {"], in: camera)
        try assertInOrder(["init(contentURL: URL) {", "access: Self.access", "private static var access:", "AVCaptureDevice.authorizationStatus(for: .video)"], in: camera)
        XCTAssertEqual(camera.components(separatedBy: "session.startRunning()").count - 1, 1)
    }

    /// iOS ends a locked camera with no camera view taking the hardware buttons. So they are taken
    /// in every phase, and a press does something only when the gate is open.
    func testTheHardwareButtonsAreItsOwnInEveryPhaseAndTakeNothingUntilItIsOpen() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        XCTAssertTrue(camera.contains("interaction.isEnabled = true"))
        XCTAssertEqual(camera.components(separatedBy: ".isEnabled = ").count - 1, 1, "and it is never turned off")
        XCTAssertFalse(camera.contains("isShutterEnabled"))
        // The viewfinder is on screen whatever the gate says, with the notice over it.
        try assertInOrder(["private var viewfinder: some View {\n        picture", "private var picture: some View {", "YapLockedPreview(session: camera.session, camera: camera, onShutter: { pressed($0) })"], in: camera)
        XCTAssertEqual(camera.components(separatedBy: "YapLockedPreview(").count - 1, 1)
        try assertInOrder([".overlay { viewfinder }", ".overlay { cover }"], in: camera)
        try assertInOrder(["private var cover: some View {", "if !hasCamera {", "Color.black"], in: camera)
        try assertInOrder([
            "private func pressed(_ event: YapShutterEvent) {", "if case .began = event {", "guard gate.phase == .open else { return }", "shutter(event)"
        ], in: camera)
        try assertInOrder(["private func shutter(_ event: YapShutterEvent) {", "case .began:", "guard isOperable else { return }"], in: camera)
    }

    func testEachPhaseSaysWhatItIsAndWhatToDo() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        try assertInOrder([
            "case .locked:", "symbol: \"lock.fill\", title: \"Camera Is Off\"", "detail: \"Privacy Lock is on. Turn it off in Yap to take photos and clips.\"",
            "primary: open,",
            "case .unknown:", "symbol: \"lock.fill\", title: \"Open Yap First\"",
            "detail: \"Yap couldn’t confirm that Privacy Lock is off. Unlock and open Yap once.\"", "primary: open, secondary: again,",
            "case .unavailable:", "title: \"Camera Unavailable\"", "primary: again, secondary: open,"
        ], in: camera)
        XCTAssertTrue(camera.contains("YapCameraNotice.Action(title: \"Open Yap\", identifier: \"locked_camera_notice_open_app\", isDisabled: isOpeningApp, perform: openYap)"))
        XCTAssertTrue(camera.contains("YapCameraNotice.Action(title: \"Try Again\", identifier: \"locked_camera_try_again\", perform: tryAgain)"))
        try assertInOrder(["private func tryAgain() {", "gate.comeBack()", "readAgain()"], in: camera)
        // Left, it says that there is no telling, as the gate does, and never nothing. A press then is
        // somebody at the camera, and asks.
        try assertInOrder(["private func pressed(_ event: YapShutterEvent) {", "if isAway { return tryAgain() }"], in: camera)
        let shown = try XCTUnwrap(camera.range(of: "private var shown: Shown {")).upperBound
        let drawn = camera[shown..<(try XCTUnwrap(camera.range(of: "private var isAway: Bool {"))).lowerBound]
        XCTAssertTrue(drawn.contains("case .held: return .unknown"))
        XCTAssertFalse(drawn.contains("isAway"), "the screen is the gate's, whatever the scene says")
        XCTAssertFalse(drawn.contains("scenePhase"))
        // Waiting is black for a quarter of a second, and then says so.
        XCTAssertTrue(camera.contains("shown == .waiting ? YapLockedCameraGate.spinnerDelay"))
        let pieces = try code("YapLockedCameraCapture/YapLockedCameraPieces.swift")
        try assertInOrder(["struct YapLockedCameraWaiting: View {", "YapCameraWaiting()", ".opacity(isShown ? 1 : 0)", "try? await Task.sleep(for: delay)", "isShown = true"], in: pieces)
        let kit = try code("Yap/Views/YapCameraThemeKit.swift")
        try assertInOrder(["struct YapCameraWaiting: View {", "ProgressView()", ".tint(.white)", "Text(\"Starting Camera…\")"], in: kit)
        try assertInOrder(["struct YapCameraNotice: View {", ".foregroundStyle(.white)", ".font(.title2.weight(.bold))", "Color.white"], in: kit)
    }

    /// Told to start, a camera that says nothing for four seconds is not waited for in the dark.
    func testACameraThatDoesNotStartSaysSoAndCanBeTriedAgain() throws {
        let camera = try code("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift")
        try assertInOrder([
            "private func watchStart() {", "guard camera.status == .starting else { return }", "try? await Task.sleep(for: YapLockedCameraGate.startTimeout)",
            "guard !Task.isCancelled, gate.phase == .open, !isAway, camera.status == .starting else { return }", "hasStalled = true"
        ], in: camera)
        try assertInOrder(["private func stopWatching() {", "watchdog?.cancel()", "hasStalled = false"], in: camera)
        try assertInOrder([".onChange(of: camera.status) { _, status in", "guard status != .starting else { return }", "stopWatching()"], in: camera)
        XCTAssertTrue(camera.contains("if status == .held || status == .unavailable { status = .starting }"), "Try Again is seen to try")
    }

    /// Fixed words and numbers, to the system's log and to one small file. Never a name or a path.
    func testWhatBecameOfALaunchIsSaidInFixedWordsOnly() throws {
        let pieces = try code("YapLockedCameraCapture/YapLockedCameraPieces.swift")
        XCTAssertTrue(pieces.contains("Logger(subsystem: \"com.yap-dictate.ios.locked-camera\", category: \"launch\")"))
        let trail = try XCTUnwrap(pieces.range(of: "final class YapLockedCameraTrail")).lowerBound
        let text = String(pieces[trail..<(try XCTUnwrap(pieces.range(of: "#if DEBUG && targetEnvironment(simulator)"))).lowerBound])
        let lines = text.components(separatedBy: "Self.log.notice(").dropFirst().map { $0.components(separatedBy: "\")\n")[0] }
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(text.components(separatedBy: "Self.log.").count - 1, 5, "and nothing is logged any other way")
        // Whatever is put into a line is one of the breadcrumb's words or a whole number, and is public.
        let numbers = ["self.crumb.reads", "self.crumb.readMilliseconds", "self.crumb.cameraMilliseconds"]
        let value = try NSRegularExpression(pattern: #"\\\(([A-Za-z.]+), privacy: \.public\)"#)
        for line in lines {
            let found = value.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { Range($0.range(at: 1), in: line).map { String(line[$0]) } }
            XCTAssertEqual(found.count, line.components(separatedBy: "\\(").count - 1, line)
            XCTAssertFalse(found.isEmpty, line)
            for name in found {
                XCTAssertTrue(name.hasSuffix(".rawValue") || numbers.contains(name), name)
            }
        }
        // And each of those words is from a list in YapCore.
        for word in ["access.rawValue", "gate.phase.rawValue", "read.rawValue", "scene.rawValue", "camera.rawValue"] {
            XCTAssertTrue(lines.contains { $0.contains("\\(\(word), privacy: .public)") }, word)
        }
        for typed in [
            "access: YapLockedCameraBreadcrumb.Access", "_ gate: YapLockedCameraGate", "let read = YapLockedCameraBreadcrumb.Read(reading)",
            "_ scene: YapLockedCameraBreadcrumb.Scene", "_ camera: YapLockedCameraBreadcrumb.Camera"
        ] {
            XCTAssertTrue(text.contains(typed), typed)
        }
        try assertInOrder([
            "private func write() {", "guard let data = crumb.data else { return }", "YapLockedCameraBreadcrumb.outdated(inDirectoryListing: names)",
            "YapLockedCameraBreadcrumb.fileName(number)), options: .atomic)"
        ], in: text)
        XCTAssertEqual(text.components(separatedBy: ".write(to:").count - 1, 1, "one file, and nothing else is written by it")
    }

    /// Yap reports them and deletes them, under Privacy Lock too, before it asks for the lock.
    func testYapReportsTheBreadcrumbsWhateverPrivacyLockSays() throws {
        let importer = try code("Yap/Services/YapLockedCaptureImporter.swift")
        let locked = "guard !YapVisualCaptureService.shared.isLockedNow() else { return }"
        try assertInOrder(["func importPending() async {", "await reportLaunches()", locked, "sessionContentURLs"], in: importer)
        try assertInOrder(["private func importSession(at directory: URL) async {", "await reportLaunches(in: directory)", locked, "intake.importSession("], in: importer)
        try assertInOrder([
            "private func reportLaunches(in directory: URL) async {", "Self.takeBreadcrumbs(in: directory)", "yapLog(.app, \"locked_camera.launch\", [",
            "\"phase\": crumb.phase.rawValue"
        ], in: importer)
        let take = try XCTUnwrap(importer.range(of: "private nonisolated static func takeBreadcrumbs(in directory: URL)")).lowerBound
        let reading = String(importer[take...])
        try assertInOrder([
            "YapLockedCameraBreadcrumb.names(inDirectoryListing: names)", "YapLockedCameraBreadcrumb(contentsOf: url)", "try? FileManager.default.removeItem(at: url)"
        ], in: reading)
        // It opens nothing but a breadcrumb, and says nothing of where it was.
        for other in ["Data(contentsOf", "YapLockedCaptureFile", "isLockedNow", "yapLog(", "lastPathComponent"] {
            XCTAssertFalse(reading.contains(other), other)
        }
        let report = String(importer[try XCTUnwrap(importer.range(of: "private func reportLaunches(in directory: URL) async {")).lowerBound..<take])
        for other in ["directory.path", "lastPathComponent", "url", "name"] {
            XCTAssertFalse(report.replacingOccurrences(of: "in: directory", with: "").contains(other), other)
        }
    }

    /// Yap's own camera under Privacy Lock says the same thing the same way, with the way to the switch.
    func testYapsOwnCameraShowsTheSameNoticeOverItsHousing() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        try assertInOrder([
            "topBar", "if let viewfinderNotice {", "viewfinderNotice", ".frame(maxWidth: .infinity, maxHeight: .infinity)", "Spacer(minLength: 12)", "YapCameraDeckView("
        ], in: camera)
        try assertInOrder([
            "private var viewfinderNotice: YapCameraNotice? {", "guard surface == .capture else { return nil }", "if isPrivacyLocked {",
            "symbol: \"lock.fill\", title: \"Camera Is Off\"", "title: \"Open Privacy Settings\"", "perform: openPrivacySettings"
        ], in: camera)
        try assertInOrder(["private func openPrivacySettings() {", "dismiss()", "model.openSettings(.privacy)"], in: camera)
        XCTAssertFalse(camera.contains("ContentUnavailableView"))
        XCTAssertFalse(camera.contains(".padding(.bottom, 260)"))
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
