// swift-tools-version: 6.0
import PackageDescription

var appSettings: [SwiftSetting] = [.swiftLanguageMode(.v5)]
// Set by scripts/build-native.mjs and by nothing else: has the compiler also write down the constants
// that Metadata.appintents is made from.
if let values = Context.environment["YAP_CONST_VALUES"], let protocols = Context.environment["YAP_CONST_PROTOCOLS"] {
    appSettings.append(.unsafeFlags([
        "-emit-const-values-path", values,
        "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", protocols,
    ]))
}

let package = Package(
    name: "yap-helper",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7")
    ],
    targets: [
        .executableTarget(
            name: "yap-helper",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: appSettings
        ),
        .testTarget(
            name: "yap-helper-tests",
            dependencies: ["yap-helper"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
