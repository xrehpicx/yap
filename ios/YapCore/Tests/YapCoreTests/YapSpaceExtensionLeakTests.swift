import Foundation
import XCTest

/// Spaces and the table are the app's own, and so is everything that draws in three dimensions. Read from the
/// sources and the project, so it holds before anything is built.
final class YapSpaceExtensionLeakTests: XCTestCase {
    private let extensions = ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"]
    private let threeD = ["RealityKit", "ARKit", "RealityFoundation", "RoomPlan", "YapSpaces"]

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    private func swiftFiles(in folder: String) throws -> [String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.appendingPathComponent(folder).path))
        return enumerator.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { "\(folder)/\($0)" }.sorted()
    }

    private func appFiles() throws -> [String] {
        try swiftFiles(in: "ios/Yap").filter { path in ["YapSpace", "YapTable"].contains { path.components(separatedBy: "/").last!.hasPrefix($0) } }
    }

    private func targets() throws -> [String: String] {
        var targets: [String: String] = [:]
        for part in try text("ios/Yap.xcodeproj/project.pbxproj").components(separatedBy: "isa = PBXNativeTarget;").dropFirst() {
            let body = part.components(separatedBy: "productType").first ?? part
            targets[try XCTUnwrap(body.components(separatedBy: "name = ").dropFirst().first?.components(separatedBy: ";").first)] = body
        }
        return targets
    }

    func testOnlyTheAppAndTheTestsLinkYapSpaces() throws {
        let targets = try targets()
        for name in extensions { XCTAssertFalse(try XCTUnwrap(targets[name], name).contains("YapSpaces"), name) }
        XCTAssertEqual(targets.filter { $0.value.contains("/* YapSpaces */") }.keys.sorted(), ["Yap", "YapCoreTests"])
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* YapSpaces in Frameworks */,").count - 1, 2)
        // Its files are in the app and nowhere else.
        let files = try appFiles()
        XCTAssertEqual(files.count, 8)
        for file in files.map({ $0.components(separatedBy: "/").last! }) {
            XCTAssertEqual(project.components(separatedBy: "/* \(file) in Sources */,").count - 1, 1, file)
        }
        let sources = project.components(separatedBy: "/* Begin PBXSourcesBuildPhase section */")[1]
            .components(separatedBy: "/* End PBXSourcesBuildPhase section */")[0].components(separatedBy: "isa = PBXSourcesBuildPhase;").dropFirst()
        for source in sources where source.contains("/* YapSpace") && !source.contains("YapSpaceTests.swift") {
            XCTAssertTrue(source.contains("/* YapApp.swift in Sources */"))
        }
    }

    func testNothingInThreeDimensionsIsNearAnExtension() throws {
        let folders = extensions.map { "ios/\($0)" } + [
            "ios/Shared", "ios/YapCore/Sources/YapCore", "ios/YapCore/Sources/YapVision", "ios/YapCore/Sources/YapTelemetry",
            "ios/YapCore/Sources/YapSemantics", "ios/YapCore/Sources/YapTrace", "ios/YapCore/Sources/YapSearch", "ios/YapCore/Sources/YapMesh"
        ]
        for folder in folders {
            for file in try swiftFiles(in: folder) {
                let lines = try text(file).components(separatedBy: "\n")
                for name in threeD { XCTAssertFalse(lines.contains { $0.trimmingCharacters(in: .whitespaces).hasSuffix("import \(name)") }, "\(file): \(name)") }
            }
        }
        // RoomPlan is where the camera of Spaces is, and in no other file of the app.
        for file in try swiftFiles(in: "ios/Yap") where !file.hasSuffix("/YapSpaceCameraView.swift") {
            XCTAssertFalse(try text(file).contains("import RoomPlan"), file)
        }
        XCTAssertFalse(try text("ios/Yap.xcodeproj/project.pbxproj").contains("RoomPlan"), "linked by its import alone")
        // Nor does what decides about Spaces need to know how they are drawn.
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapSpaces") {
            for line in try text(file).components(separatedBy: "\n") where line.hasPrefix("import ") {
                XCTAssertTrue([
                    "import Accelerate", "import Combine", "import CoreGraphics", "import CryptoKit", "import Foundation", "import ImageIO",
                    "import Network", "import YapCore", "import YapMesh", "import simd"
                ].contains(line), "\(file): \(line)")
            }
        }
    }

    func testNothingOfItIsInTheAppGroupOrInALog() throws {
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapSpaces") + appFiles() {
            let source = try text(file)
            for word in ["containerURL", "group.com", "appGroup", "NSLog(", "os_log(", "Logger(", "yapLog(", " print("] {
                XCTAssertFalse(source.contains(word), "\(file): \(word)")
            }
        }
        XCTAssertTrue(try text("ios/Yap/Services/YapSpacesModel.swift").contains(".applicationSupportDirectory"))
    }

    /// Splats need an SDK that Xcode 26.3 does not have.
    func testSplatsAreBehindBothChecks() throws {
        let scene = try text("ios/Yap/Views/YapSpaceScene.swift")
        var isGuarded = false
        for line in scene.components(separatedBy: "\n") {
            if line.contains("#if compiler(>=6.3)") { isGuarded = true }
            if line.trimmingCharacters(in: .whitespaces) == "#endif" || line.contains("#else") { isGuarded = false }
            if line.contains("GaussianSplatComponent(") || line.contains("GaussianSplatResource") { XCTAssertTrue(isGuarded, line) }
        }
        XCTAssertTrue(scene.contains("@available(iOS 27.0, macOS 27.0, *)") || scene.contains("#available(iOS 27.0, macOS 27.0, *)"))
        for file in try appFiles() where !file.hasSuffix("YapSpaceScene.swift") { XCTAssertFalse(try text(file).contains("GaussianSplat"), file) }
    }

    /// What it says is in its pitch, so the speed that somebody listens to voice notes at is not for it.
    func testTheChimeIsPlayedAsItIs() throws {
        let player = try text("ios/Yap/Services/YapChatVoiceService.swift")
        XCTAssertTrue(player.contains("duration: 1.6, isChime: true, file:"))
        XCTAssertTrue(player.contains("player.enableRate = !isChime"))
        XCTAssertTrue(player.contains("player.rate = isChime ? 1 : rate"))
        XCTAssertEqual(player.components(separatedBy: ".rate = ").count - 1, 2)
        XCTAssertTrue(player.contains("if isPlaying, !isChime { player?.rate = rate }"))
    }

    /// Whoever owns the players is asked right before anything on a wall begins.
    func testNoVideoBeginsWithoutAsking() throws {
        let scene = try text("ios/Yap/Views/YapSpaceScene.swift")
        XCTAssertEqual(scene.components(separatedBy: ".play()").count, scene.components(separatedBy: "willPlay(player) { player.play() }").count)
        let model = try text("ios/Yap/Services/YapSpacesModel.swift")
        XCTAssertTrue(model.contains("func willPlay(_ player: AVPlayer) -> Bool {\n        guard !isLocked else {"))
        XCTAssertTrue(model.contains("private var isLocked: Bool { app.yapperLock.isLocked || YapMeetingPlaybackGate.shared.isLocked }"))
    }

    /// An iPhone has room for one of them: with two, the camera stayed black.
    func testTheRoomIsOffTheScreenWhileTheCameraIsOn() throws {
        let page = try text("ios/Yap/Views/YapSpaceView.swift"), camera = try text("ios/Yap/Views/YapSpaceCameraView.swift")
        XCTAssertTrue(page.contains("if cover != nil { Color.clear }"))
        XCTAssertTrue(page.contains("stage.rest()"))
        XCTAssertTrue(page.contains("stage.leave()"), "and nothing is left of it afterwards")
        XCTAssertTrue(page.contains(".fullScreenCover(item: $cover)"))
        XCTAssertFalse(camera.contains("frame: .zero"))
        XCTAssertTrue(camera.contains("view.environment.background = .cameraFeed()"))
        XCTAssertTrue(camera.contains("guard !hasSaid, window != nil, bounds.width > 1, bounds.height > 1 else { return }"))
        // Each goes before the next comes: on the way out, to another scan, and under the lock.
        XCTAssertEqual(camera.components(separatedBy: ".close()\n        dismiss()").count - 1, 2)
        XCTAssertEqual(camera.components(separatedBy: "dismiss()").count - 1, 3, "the third is after the room was kept, with no camera on")
        for leaves in ["stage.leave()\n        next()", "keep(name) { stage.leave() }", "leave()\n        onMade(id)"] { XCTAssertTrue(camera.contains(leaves), leaves) }
        for lock in [page, try text("native/Sources/yap-helper/Spaces/SpacesViews.swift")] {
            XCTAssertTrue(lock.contains("stage.scene.stop()\n            stage.rest()\n            YapSpaceFurniture.forget()"))
        }
        // And never at once: a view that is made right after another went stays empty.
        XCTAssertEqual(camera.components(separatedBy: "!= nil { YapSpaceGap.begin() }").count - 1, 2)
        XCTAssertTrue(camera.contains("while YapSpaceGap.left > 0 {"))
        XCTAssertTrue(try text("ios/Yap/Views/YapSpaceScene.swift").contains("self.made = nil\n        YapSpaceGap.begin()"))
        // The sample is for the Simulator.
        XCTAssertTrue(camera.contains("#if DEBUG && targetEnvironment(simulator)\n/// Where the picture of the camera would be."))
        // No Space without a scan.
        for file in try appFiles() { XCTAssertFalse(try text(file).contains("YapSpacePlane.room("), file) }
        XCTAssertFalse(try text("ios/Yap/Views/YapSpacesView.swift").contains("addSpace("))
    }

    /// The camera, the host and the microphone each ask for the lock themselves.
    func testThePlacesThatOpenSomethingAskForTheLock() throws {
        let camera = try text("ios/Yap/Views/YapSpaceCameraView.swift")
        func body(_ start: String, in text: String) throws -> String {
            let from = try XCTUnwrap(text.range(of: start), start)
            return String(text[from.upperBound...].components(separatedBy: "\n    }\n")[0])
        }
        // Before the question for the camera, and after it.
        let open = try body("func open(isLocked: @escaping () -> Bool) async {", in: camera)
        let parts = open.components(separatedBy: "requestAccess(for: .video)")
        XCTAssertEqual(parts.count, 2)
        for part in parts { XCTAssertTrue(part.contains("guard !isLocked() else { return fail(.locked) }")) }
        XCTAssertEqual(camera.components(separatedBy: "requestAccess(").count - 1, 1)
        // No view before the answer, and none left when it is closed before anything began.
        XCTAssertEqual(open.components(separatedBy: "phase = .starting").count - 1, 1)
        XCTAssertTrue(open.contains("isAllowed = true\n"))
        XCTAssertLessThan(try XCTUnwrap(open.range(of: "isAllowed = true")).lowerBound, try XCTUnwrap(open.range(of: "phase = .starting")).lowerBound)
        XCTAssertTrue(try body("    func close() {\n        turn += 1", in: camera).contains("\n        end()\n"))
        XCTAssertEqual(camera.components(separatedBy: "YapSpaceEyeSurface(eye: ").count, camera.components(separatedBy: ".turn).ignoresSafeArea()").count)
        // Both pages hear of a lock that was on before them, and of Yap being put away.
        XCTAssertEqual(camera.components(separatedBy: ".onChange(of: isLocked, initial: true)").count - 1, 2)
        XCTAssertEqual(camera.components(separatedBy: ".follow(phase").count - 1, 2)
        XCTAssertTrue(try body("func follow(_ scene: ScenePhase, start: () -> Void) {", in: camera).contains("case .background: close()"))
        // One place begins, right after it has asked. Every session is run in a `begin` of its kind.
        XCTAssertTrue(try body("private func beginIfReady() {", in: camera).contains("guard !isLocked() else { return fail(.locked) }\n        isRunning = true\n        begin()"))
        XCTAssertEqual(camera.components(separatedBy: " begin()\n").count - 1, 1)
        let begins = camera.components(separatedBy: "override fileprivate func begin() {").dropFirst().map { $0.components(separatedBy: "\n    }\n")[0] }
        let runs = { (text: String) in text.components(separatedBy: "ession.run(").count - 1 }
        XCTAssertEqual(begins.map(runs), [1, 2])
        XCTAssertEqual(runs(camera), 3)
        XCTAssertTrue(try body("fileprivate func mayGoOn() -> Bool {", in: camera).contains("guard !isLocked() else {\n            fail(.locked)"))
        // Whatever a session says goes through that.
        for line in camera.components(separatedBy: "\n    func session(").dropFirst() {
            XCTAssertTrue(line.components(separatedBy: "\n    }\n")[0].contains("mayGoOn()") || line.contains("{ take(anchors) }"), String(line.prefix(80)))
        }
        for name in ["take(_ anchors: [ARAnchor]) {", "saw(_ room: CapturedRoom, _ turn: Int) {", "keep(_ found: YapSpaceFound) {", "finish() {", "wait() {"] {
            XCTAssertTrue(try body("func \(name)", in: camera).contains("mayGoOn()"), name)
        }
        let lock = try text("ios/Yap/Services/YapYapperID.swift")
        let first = try XCTUnwrap(lock.range(of: "spaces.setLocked(true)")), then = try XCTUnwrap(lock.range(of: "chats.setLocked(isShut)"))
        XCTAssertLessThan(first.lowerBound, then.lowerBound, "the table hears, so it goes first")
        let info = try text("ios/Yap/Info.plist")
        XCTAssertTrue(info.contains("<string>_yap-space._tcp</string>"))
    }

    /// Under the lock the zoom sets nothing on the camera, and nobody finds it closer than they left it.
    func testTheZoomAsksForTheLockAndIsGoneWithTheCamera() throws {
        let camera = try text("ios/Yap/Views/YapSpaceCameraView.swift")
        func body(_ start: String) throws -> String {
            let from = try XCTUnwrap(camera.range(of: start), start)
            return String(camera[from.upperBound...].components(separatedBy: "\n    }\n")[0])
        }
        XCTAssertTrue(try body("func setZoom(_ wanted: Double, smoothly: Bool) {").hasPrefix("\n        guard !isLocked() else {"))
        XCTAssertTrue(try body("private func findZoom() {").hasPrefix("\n        guard !isLocked() else { return }"))
        XCTAssertTrue(try body("    func close() {\n        turn += 1").contains("leaveZoom()\n        end()\n"))
        // One place sets it, within what the format allows at that moment: anything else ends the app.
        XCTAssertEqual(camera.components(separatedBy: "videoZoomFactor = ").count - 1, 1)
        XCTAssertEqual(camera.components(separatedBy: "try device.lockForConfiguration()").count - 1, 1)
        XCTAssertTrue(try body("private static func set(_ device: AVCaptureDevice,").contains("min(max(CGFloat(factor), low), high)"))
        // Depth is laid over the picture, and the scanner does not zoom with it.
        XCTAssertTrue(try body("private func sampleLiveDepth() {").contains("guard !isZoomed,"))
    }

    /// Without the safe area left out round the frame there were black bars over and under the picture.
    func testThePictureOfASpaceGoesFromEdgeToEdge() throws {
        let camera = try text("ios/Yap/Views/YapSpaceCameraView.swift")
        let start = try XCTUnwrap(camera.range(of: "private func viewfinder<Picture: View>("))
        let body = camera[start.upperBound...].components(separatedBy: "\n    }\n")[0]
        XCTAssertTrue(body.hasSuffix(".frame(maxWidth: .infinity, maxHeight: .infinity)\n        .ignoresSafeArea()"))
    }

    /// One row at the top of each camera, and the Spaces of Yap's own are behind a button that is not there under the lock.
    func testTheSpacesAreBehindOneButtonInTheCamera() throws {
        let camera = try text("ios/Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("if surface == .capture, !isPrivacyLocked, !camera.isRecording {\n                    YapCameraSpacesMenu("))
        XCTAssertTrue(camera.contains("guard !spaces.isLocked else { return [] }"))
        let start = try XCTUnwrap(camera.range(of: "private func openSpace(_ spaceID: String, _ dimensionID: UUID) {"))
        let body = camera[start.upperBound...].components(separatedBy: "\n    }\n")[0]
        var from = body.startIndex
        for step in ["guard !isLockedNow(), !camera.isRecording else { return }", "camera.stop()", "camera.whenIdle {", "guard !isLockedNow() else { return }", "openedSpaceDimension = "] {
            let found = try XCTUnwrap(body.range(of: step, range: from..<body.endIndex), step)
            from = found.upperBound
        }
    }
}
