import CryptoKit
import Foundation
import XCTest
@testable import YapTrace

/// Where Trace may be, and where a position may be. Read from the sources and the project, so it
/// holds before anything is built. `otool -L` on the built extensions is the other half.
final class YapTraceExtensionLeakTests: XCTestCase {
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
        return enumerator.compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasPrefix(".build") }.map { "\(folder)/\($0)" }.sorted()
    }

    private static let locationFrameworks = ["CoreLocation", "MapKit", "CoreLocationUI", "WeatherKit", "YapTrace"]

    // MARK: Who links it

    func testOnlyTheAppAndTheTestsLinkYapTrace() throws {
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        let targets = project.components(separatedBy: "isa = PBXNativeTarget;").dropFirst()
        var linking: [String] = []
        for target in targets {
            let body = target.components(separatedBy: "productType").first ?? target
            let name = body.components(separatedBy: "name = ").dropFirst().first?.components(separatedBy: ";").first
            if body.contains("/* YapTrace */") { linking.append(try XCTUnwrap(name)) }
        }
        XCTAssertEqual(linking.sorted(), ["Yap", "YapCoreTests"])
        // One line each in the Frameworks phases of those two.
        XCTAssertEqual(project.components(separatedBy: "/* YapTrace in Frameworks */,").count - 1, 2)
        XCTAssertFalse(project.contains("CoreLocation.framework"))
        XCTAssertFalse(project.contains("MapKit.framework"))
    }

    func testNoExtensionAndNothingTheyShareImportsLocation() throws {
        let folders = [
            "ios/YapKeyboard", "ios/YapLiveActivity", "ios/YapLockedCameraCapture", "ios/Shared", "ios/YapCore/Sources/YapCore",
            "ios/YapCore/Sources/YapVision", "ios/YapCore/Sources/YapTelemetry", "ios/YapCore/Sources/YapSemantics",
        ]
        for folder in folders {
            let files = try swiftFiles(in: folder)
            XCTAssertFalse(files.isEmpty, folder)
            for file in files {
                let source = try text(file)
                for framework in Self.locationFrameworks {
                    XCTAssertNil(
                        source.range(of: #"(?m)^\s*(@\w+\s+)*import\s+(\w+\s+)?\#(framework)\b"#, options: .regularExpression),
                        "\(file) imports \(framework)")
                }
                XCTAssertFalse(source.contains("CLLocation"), file)
                XCTAssertFalse(source.contains("CLVisit"), file)
                XCTAssertFalse(source.contains("CLGeocoder"), file)
            }
        }
    }

    func testOnlyTheAppAsksForLocationAndNeverInTheBackground() throws {
        func plist(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        for target in ["YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture"] {
            for key in try plist("ios/\(target)/Info.plist").keys {
                XCTAssertFalse(key.hasPrefix("NSLocation"), "\(target): \(key)")
            }
        }
        let app = try plist("ios/Yap/Info.plist")
        XCTAssertEqual(app.keys.filter { $0.hasPrefix("NSLocation") }.sorted(), [
            "NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationWhenInUseUsageDescription",
        ])
        for key in app.keys where key.hasPrefix("NSLocation") {
            let words = try XCTUnwrap(app[key] as? String)
            XCTAssertTrue(words.contains("Only the place's name is kept, never your position."), key)
            XCTAssertTrue(words.contains("blurred to about a kilometre"), key)
        }
        XCTAssertEqual(app["UIBackgroundModes"] as? [String], ["audio", "bluetooth-central", "bluetooth-peripheral", "processing"])
        // The Mac's two halves of the same.
        let build = try text("scripts/build-native.mjs")
        XCTAssertTrue(build.contains("<key>NSLocationUsageDescription</key>"))
        XCTAssertTrue(build.contains("<key>NSLocationWhenInUseUsageDescription</key>"))
        XCTAssertEqual(
            try plist("native/Resources/Yap.entitlements")["com.apple.security.personal-information.location"] as? Bool, true)
    }

    // MARK: Where a position may be

    /// Every Trace source on both platforms, by folder and by name.
    private func traceFiles() throws -> [String] {
        let whole = ["ios/YapCore/Sources/YapCore/Trace", "ios/YapCore/Sources/YapTrace", "native/Sources/yap-helper/Trace"]
        let named = try (swiftFiles(in: "ios/Yap") + swiftFiles(in: "ios/Shared")).filter { file in
            let name = (file as NSString).lastPathComponent
            return name.contains("Trace") || name.contains("Place")
        }
        return try whole.flatMap(swiftFiles) + named
    }

    func testAPositionIsOnlyEverKnownToTwoFiles() throws {
        let permitted = ["YapPlaceResolver.swift", "YapPlaceAnchor.swift"]
        let files = try traceFiles()
        XCTAssertGreaterThan(files.count, 6)
        let position = try NSRegularExpression(
            pattern: #"latitude|longitude|coordinate|CLLocation(?!Manager)|CLVisit|CLPlacemark"#, options: .caseInsensitive)
        for file in files where !permitted.contains((file as NSString).lastPathComponent) {
            let source = try text(file)
            for match in position.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                XCTFail("\(file) says \((source as NSString).substring(with: match.range))")
            }
        }
        // And in those two it is a local: nothing they declare can be stored or sent.
        for file in files where permitted.contains((file as NSString).lastPathComponent) {
            let source = try text(file)
            XCTAssertFalse(source.contains("Codable"), file)
            XCTAssertFalse(source.contains("Encodable"), file)
            XCTAssertNil(
                source.range(of: #"(?m)^    (\w+ )*(var|let) \w*(latitude|longitude|coordinate|location)\w*\b"#,
                             options: [.regularExpression, .caseInsensitive]),
                "\(file) keeps a position")
        }
    }

    func testNoTraceFileLogsAnythingButCounts() throws {
        for file in try traceFiles() {
            let source = try text(file)
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint("] {
                XCTAssertFalse(source.contains(call), "\(file): \(call)")
            }
            for line in source.components(separatedBy: "\n") where line.contains("Log.info(") || line.contains(".log(") {
                for word in ["label", "title", "host", "topic", ".app)", "appId", "place.", "error.localizedDescription", "url", "path"] {
                    XCTAssertFalse(line.contains(word), "\(file) logs \(word): \(line)")
                }
            }
        }
    }

    // MARK: Tokens

    private let key = SymmetricKey(data: Data(repeating: 7, count: 32))

    func testCellsAreGeohashes() throws {
        // The example everybody uses: u4pruydqqvj.
        let cells = try XCTUnwrap(YapPlaceAnchor.cells(latitude: 57.64911, longitude: 10.40744))
        XCTAssertEqual(cells.first, "u4pruyd")
        XCTAssertEqual(Set(cells).count, YapPlaceAnchor.count)
        XCTAssertNil(YapPlaceAnchor.cells(latitude: .nan, longitude: 0))
        XCTAssertNil(YapPlaceAnchor.cells(latitude: 91, longitude: 0))
        // The date line and the poles have neighbours too.
        XCTAssertEqual(YapPlaceAnchor.cells(latitude: 0, longitude: 180)?.count, YapPlaceAnchor.count)
        XCTAssertEqual(YapPlaceAnchor.cells(latitude: 90, longitude: -180)?.count, YapPlaceAnchor.count)
    }

    func testAPlaceIsRecognisedNearbyAndOnlyWithItsKey() throws {
        func tokens(_ latitude: Double, _ longitude: Double, _ key: SymmetricKey) throws -> [String] {
            try XCTUnwrap(YapPlaceAnchor.tokens(latitude: latitude, longitude: longitude, key: key))
        }
        let office = try tokens(52.5200, 13.4050, key)
        let anchors = ["office": office]
        XCTAssertEqual(YapPlaceAnchor.match(try tokens(52.5200, 13.4050, key), in: anchors), "office")
        // About 100 metres north, and about 2 kilometres.
        XCTAssertEqual(YapPlaceAnchor.match(try tokens(52.5209, 13.4050, key), in: anchors), "office")
        XCTAssertNil(YapPlaceAnchor.match(try tokens(52.5380, 13.4050, key), in: anchors))
        // Another device's key makes other tokens of the same square.
        let other = SymmetricKey(data: Data(repeating: 8, count: 32))
        XCTAssertTrue(Set(try tokens(52.5200, 13.4050, other)).isDisjoint(with: office))
        // Of two places side by side, the one that was named right here.
        let next = try tokens(52.5214, 13.4050, key)
        XCTAssertEqual(YapPlaceAnchor.match(next, in: ["a": office, "b": next]), "b")
        XCTAssertEqual(YapPlaceAnchor.match(office, in: ["a": office, "b": next]), "a")
        for token in office { XCTAssertNotNil(token.range(of: "^[0-9a-f]{32}$", options: .regularExpression)) }
    }
}
