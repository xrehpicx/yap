// swift-tools-version: 6.0
import PackageDescription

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
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "yap-helper-tests",
            dependencies: ["yap-helper", "YapObjCBridge"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
