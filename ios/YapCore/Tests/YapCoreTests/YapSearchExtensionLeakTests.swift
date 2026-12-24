import Foundation
import XCTest

/// The search index is the app's own. Read from the sources and the project, so it holds before
/// anything is built; `otool -L` on the built extensions is the other half.
final class YapSearchExtensionLeakTests: XCTestCase {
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

    /// The body of each native target, by its name.
    private func targets() throws -> [String: String] {
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        var targets: [String: String] = [:]
        for part in project.components(separatedBy: "isa = PBXNativeTarget;").dropFirst() {
            let body = part.components(separatedBy: "productType").first ?? part
            let name = body.components(separatedBy: "name = ").dropFirst().first?.components(separatedBy: ";").first
            targets[try XCTUnwrap(name)] = body
        }
        return targets
    }

    func testOnlyTheAppAndTheTestsLinkYapSearch() throws {
        let targets = try targets()
        let extensions = ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"]
        for name in extensions {
            XCTAssertFalse(try XCTUnwrap(targets[name], name).contains("YapSearch"), name)
        }
        XCTAssertEqual(targets.filter { $0.value.contains("/* YapSearch */") }.keys.sorted(), ["Yap", "YapCoreTests"])

        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* YapSearch in Frameworks */,").count - 1, 2)
        XCTAssertFalse(project.lowercased().contains("sqlite"), "nothing links SQLite by itself")
        // In the Frameworks phases of those two, and of no other target.
        let phases = project.components(separatedBy: "/* Begin PBXFrameworksBuildPhase section */")[1]
            .components(separatedBy: "/* End PBXFrameworksBuildPhase section */")[0].components(separatedBy: "/* Frameworks */ = {").dropFirst()
        XCTAssertGreaterThanOrEqual(phases.count, 6)
        for phase in phases where phase.contains("YapSearch") {
            XCTAssertTrue(phase.contains("/* YapTrace in Frameworks */"), "the app and its tests link Trace, and no extension does")
        }
    }

    func testNoExtensionAndNothingTheyShareImportsIt() throws {
        let folders = [
            "ios/YapKeyboard", "ios/YapLiveActivity", "ios/YapShareExtension", "ios/YapLockedCameraCapture", "ios/Shared",
            "ios/YapCore/Sources/YapCore", "ios/YapCore/Sources/YapVision", "ios/YapCore/Sources/YapTelemetry",
            "ios/YapCore/Sources/YapSemantics", "ios/YapCore/Sources/YapTrace",
        ]
        for folder in folders {
            let files = try swiftFiles(in: folder)
            XCTAssertFalse(files.isEmpty, folder)
            for file in files {
                let source = try text(file)
                for module in ["YapSearch", "SQLite3"] {
                    XCTAssertNil(
                        source.range(of: #"(?m)^\s*(@\w+(\(\w+\))?\s+)*(\w+\s+)?import\s+(\w+\s+)?\#(module)\b"#, options: .regularExpression),
                        "\(file) imports \(module)")
                }
            }
        }
    }

    func testThePackageKeepsItApart() throws {
        let package = try text("ios/YapCore/Package.swift")
        XCTAssertTrue(package.contains(#"name: "YapSearch","# + "\n            targets: [\"YapSearch\"]"))
        for module in ["YapCore", "YapVision", "YapTelemetry", "YapSemantics", "YapTrace"] {
            let target = try XCTUnwrap(package.components(separatedBy: ".target(\n            name: \"\(module)\",").dropFirst().first)
            XCTAssertFalse(try XCTUnwrap(target.components(separatedBy: "]\n        ),").first).contains("YapSearch"), module)
        }
        // And it brings nothing that is not Apple's.
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapSearch") {
            for line in try text(file).components(separatedBy: "\n") where line.hasPrefix("import ") {
                XCTAssertTrue(["import Combine", "import Foundation", "import SQLite3", "import YapCore"].contains(line), "\(file): \(line)")
            }
        }
    }

    func testTheIndexIsNotInTheAppGroupAndIsNeverLogged() throws {
        let model = try text("ios/Yap/Services/YapGlobalSearchModel.swift")
        XCTAssertTrue(model.contains(".applicationSupportDirectory"))
        XCTAssertFalse(model.contains("containerURL"))
        for file in try swiftFiles(in: "ios/YapCore/Sources/YapSearch") + ["ios/Yap/Services/YapGlobalSearchModel.swift", "ios/Yap/Views/YapGlobalSearchSheet.swift"] {
            let source = try text(file)
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog("] { XCTAssertFalse(source.contains(call), "\(file): \(call)") }
        }
    }
}
