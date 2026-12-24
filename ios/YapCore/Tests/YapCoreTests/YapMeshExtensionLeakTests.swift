import Foundation
import XCTest

/// Chats are the app's own. Read from the sources and the project, so it holds before anything is built;
/// `otool -L` on the built extensions is the other half.
final class YapMeshExtensionLeakTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func swiftFiles(in folder: String) throws -> [String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.appendingPathComponent(folder).path))
        return enumerator.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { "\(folder)/\($0)" }.sorted()
    }

    private func targets() throws -> [String: String] {
        var targets: [String: String] = [:]
        for part in try text("ios/Yap.xcodeproj/project.pbxproj").components(separatedBy: "isa = PBXNativeTarget;").dropFirst() {
            let body = part.components(separatedBy: "productType").first ?? part
            targets[try XCTUnwrap(body.components(separatedBy: "name = ").dropFirst().first?.components(separatedBy: ";").first)] = body
        }
        return targets
    }

    func testOnlyTheAppAndTheTestsLinkYapMesh() throws {
        let targets = try targets()
        for name in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
            XCTAssertFalse(try XCTUnwrap(targets[name], name).contains("YapMesh"), name)
        }
        XCTAssertEqual(targets.filter { $0.value.contains("/* YapMesh */") }.keys.sorted(), ["Yap", "YapCoreTests"])
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* YapMesh in Frameworks */,").count - 1, 2)
        let phases = project.components(separatedBy: "/* Begin PBXFrameworksBuildPhase section */")[1]
            .components(separatedBy: "/* End PBXFrameworksBuildPhase section */")[0].components(separatedBy: "/* Frameworks */ = {").dropFirst()
        for phase in phases where phase.contains("YapMesh") {
            XCTAssertTrue(phase.contains("/* YapTrace in Frameworks */"), "the app and its tests link Trace, and no extension does")
        }
        // The app's own files of Chats are in the app and nowhere else.
        let files = try Self.chatFiles(root)
        XCTAssertEqual(files.count, 19)
        for file in files.map({ $0.components(separatedBy: "/").last! }) {
            XCTAssertEqual(project.components(separatedBy: "/* \(file) in Sources */,").count - 1, 1, file)
        }
        let sources = project.components(separatedBy: "/* Begin PBXSourcesBuildPhase section */")[1]
            .components(separatedBy: "/* End PBXSourcesBuildPhase section */")[0].components(separatedBy: "isa = PBXSourcesBuildPhase;").dropFirst()
        XCTAssertEqual(sources.filter { $0.contains("YapChatsModel.swift") }.count, 1)
        XCTAssertTrue(try XCTUnwrap(sources.first { $0.contains("YapChatsModel.swift") }).contains("/* YapApp.swift in Sources */"))
    }

    /// The app's own files of Chats.
    static func chatFiles(_ root: URL) throws -> [String] {
        try ["ios/Yap/Views", "ios/Yap/Services"].flatMap { folder in
            try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)
                .filter { $0.hasPrefix("YapChat") && $0.hasSuffix(".swift") && !$0.contains("Sample") }.map { "\(folder)/\($0)" }
        }.sorted()
    }

    func testNoExtensionAndNothingTheyShareKnowsOfIt() throws {
        let folders = [
            "ios/YapKeyboard", "ios/YapLiveActivity", "ios/YapShareExtension", "ios/YapLockedCameraCapture", "ios/Shared",
            "ios/YapCore/Sources/YapCore", "ios/YapCore/Sources/YapVision", "ios/YapCore/Sources/YapTelemetry",
            "ios/YapCore/Sources/YapSemantics", "ios/YapCore/Sources/YapTrace", "ios/YapCore/Sources/YapSearch",
        ]
        for folder in folders {
            let files = try swiftFiles(in: folder)
            XCTAssertFalse(files.isEmpty, folder)
            for file in files { XCTAssertFalse(try text(file).contains("YapMesh"), file) }
        }
    }

    func testThePackageKeepsItApart() throws {
        let package = try text("ios/YapCore/Package.swift")
        XCTAssertTrue(package.contains(#"name: "YapMesh","# + "\n            targets: [\"YapMesh\"]"))
        for module in ["YapCore", "YapVision", "YapTelemetry", "YapSemantics", "YapTrace", "YapSearch"] {
            let target = try XCTUnwrap(package.components(separatedBy: ".target(\n            name: \"\(module)\",").dropFirst().first)
            XCTAssertFalse(try XCTUnwrap(target.components(separatedBy: "]\n        ),").first).contains("YapMesh"), module)
        }
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapMesh") {
            for line in try text(file).components(separatedBy: "\n") where line.hasPrefix("import ") {
                XCTAssertTrue(["import AVFoundation", "import Combine", "import CryptoKit", "import Foundation", "import Network", "import SQLite3", "import YapCore"].contains(line), "\(file): \(line)")
            }
        }
    }

    func testNothingOfItIsInTheAppGroupOrInALog() throws {
        let service = try text("ios/Yap/Services/YapChatsModel.swift")
        XCTAssertTrue(service.contains(".applicationSupportDirectory"))
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapMesh") + Self.chatFiles(root) {
            let source = try text(file)
            for word in ["containerURL", "group.com", "appGroup", "print(", "NSLog(", "os_log(", "Logger(", "yapLog("] {
                XCTAssertFalse(source.contains(word), "\(file): \(word)")
            }
        }
    }

    /// Nothing of it runs for somebody without a tab: one place makes the engine, and the tab or Nearby wakes it.
    func testOnlyTheTabAndNearbyWakeIt() throws {
        for file in try swiftFiles(in: "ios/Yap") where !file.hasSuffix("YapChatsModel.swift") && !file.contains("Sample") {
            XCTAssertFalse(try text(file).contains("YapMeshEngine("), file)
        }
        let model = try text("ios/Yap/Services/YapChatsModel.swift")
        XCTAssertTrue(model.contains("guard !isAwake else { return }"))
        XCTAssertTrue(model.contains("if hasIdentity, isNearbyOn { wake() }"))
        XCTAssertTrue(model.contains("guard isAwake, !isRecording else { return }"))
        let info = try text("ios/Yap/Info.plist")
        XCTAssertTrue(info.contains("<string>_yap-mesh._tcp</string>") && info.contains("<string>_yap-sync._tcp</string>"))
    }
}
