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
        for file in ["YapMeshService.swift", "YapMeshRehearsalView.swift"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file) in Sources */,").count - 1, 1, file)
        }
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
                XCTAssertTrue(["import CryptoKit", "import Foundation", "import Network", "import SQLite3", "import YapCore"].contains(line), "\(file): \(line)")
            }
        }
    }

    func testNothingOfItIsInTheAppGroupOrInALog() throws {
        let service = try text("ios/Yap/Services/YapMeshService.swift")
        XCTAssertTrue(service.contains(".applicationSupportDirectory"))
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapMesh") + ["ios/Yap/Services/YapMeshService.swift", "ios/Yap/Views/YapMeshRehearsalView.swift"] {
            let source = try text(file)
            for word in ["containerURL", "group.com", "appGroup", "print(", "NSLog(", "os_log(", "Logger(", "yapLog("] {
                XCTAssertFalse(source.contains(word), "\(file): \(word)")
            }
        }
    }

    /// Nobody sees any of it without asking for it when Yap is started.
    func testItIsBehindTheRehearsalFlag() throws {
        let service = try text("ios/Yap/Services/YapMeshService.swift")
        XCTAssertTrue(service.contains("YapMeshRehearsal"))
        XCTAssertTrue(service.contains("#if DEBUG"))
        for file in try swiftFiles(in: "ios/Yap") where !file.hasSuffix("YapMeshService.swift") {
            XCTAssertFalse(try text(file).contains("YapMeshEngine("), file)
        }
        let info = try text("ios/Yap/Info.plist")
        XCTAssertTrue(info.contains("<string>_yap-mesh._tcp</string>") && info.contains("<string>_yap-sync._tcp</string>"))
    }
}
