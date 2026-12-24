import Foundation
import XCTest

/// Spaces and the table are the app's own, and so is everything that draws in three dimensions. Read from the
/// sources and the project, so it holds before anything is built.
final class YapSpaceExtensionLeakTests: XCTestCase {
    private let extensions = ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"]
    private let threeD = ["RealityKit", "ARKit", "RealityFoundation", "YapSpaces"]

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
        XCTAssertTrue(scene.contains("#available(iOS 27.0, macOS 27.0, *)"))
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

    /// The camera, the host and the microphone each ask for the lock themselves.
    func testThePlacesThatOpenSomethingAskForTheLock() throws {
        let camera = try text("ios/Yap/Views/YapSpaceCameraView.swift")
        let start = try XCTUnwrap(camera.range(of: "view.session.run(")), before = camera[..<start.lowerBound]
        XCTAssertTrue(before.contains("guard !isLocked(), self.turn == turn else { return }"), "after the question for the camera")
        XCTAssertEqual(camera.components(separatedBy: "session.run(").count - 1, 1)
        XCTAssertTrue(camera.contains("func session(_ session: ARSession, didUpdate frame: ARFrame) {\n        guard isRunning else { return }\n        // Saved by somebody who has not told this page.\n        guard !isLocked() else { return stop() }"))
        let lock = try text("ios/Yap/Services/YapYapperID.swift")
        let first = try XCTUnwrap(lock.range(of: "spaces.setLocked(true)")), then = try XCTUnwrap(lock.range(of: "chats.setLocked(isShut)"))
        XCTAssertLessThan(first.lowerBound, then.lowerBound, "the table hears, so it goes first")
        let info = try text("ios/Yap/Info.plist")
        XCTAssertTrue(info.contains("<string>_yap-space._tcp</string>"))
    }
}
