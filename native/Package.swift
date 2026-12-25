// swift-tools-version: 6.0
import PackageDescription

var appSettings: [SwiftSetting] = [.swiftLanguageMode(.v5)]
// Set by scripts/build-native.mjs and by nothing else: has the compiler also write down the constants
// that Metadata.appintents is made from.
if let protocols = Context.environment["YAP_CONST_PROTOCOLS"] {
    if let values = Context.environment["YAP_CONST_VALUES"] {
        appSettings.append(.unsafeFlags([
            "-emit-const-values-path", values,
            "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", protocols,
        ]))
    } else {
        appSettings.append(.unsafeFlags([
            "-emit-const-values",
            "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", protocols,
        ]))
    }
}

let package = Package(
    name: "yap-helper",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7")
    ],
    targets: [
        // Objective-C, for the one thing Swift cannot do: catch an NSException. Linked into yap-helper.
        .target(name: "YapObjCBridge"),
        .executableTarget(
            name: "yap-helper",
            dependencies: ["YapObjCBridge", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: appSettings
        ),
        .testTarget(
            name: "yap-helper-tests",
            dependencies: ["yap-helper", "YapObjCBridge"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
