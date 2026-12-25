// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YapCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "YapCore",
            targets: ["YapCore"]
        ),
        // Text recognition for photos. Linked by the Yap app only: it imports Vision, which
        // the keyboard and Live Activity extensions must not carry.
        .library(
            name: "YapVision",
            targets: ["YapVision"]
        ),
        // Yap's own resource usage: the samples, the store and the upload to a paired Mac.
        // Linked by the Yap app only. The keyboard, the Live Activity and the Lock Screen
        // camera never sample or upload, and carry none of this.
        .library(
            name: "YapTelemetry",
            targets: ["YapTelemetry"]
        ),
        // Search by meaning, with the vectors that come with iOS. Linked by the Yap app only: it
        // imports NaturalLanguage for them, which the extensions must not get from here.
        .library(
            name: "YapSemantics",
            targets: ["YapSemantics"]
        ),
        // Ambient Trace on this iPhone: Places, the store and the sync with a paired Mac. Linked
        // by the Yap app only: it imports CoreLocation, which no extension may carry.
        .library(
            name: "YapTrace",
            targets: ["YapTrace"]
        ),
        // Search over every day of Ambient, the meetings, photos and people. Linked by the Yap app
        // only: it imports SQLite3, and its index is in the app's own container, where no
        // extension can read it.
        .library(
            name: "YapSearch",
            targets: ["YapSearch"]
        ),
        // Chats between devices that are near each other: the crypto, the store and the links. Linked
        // by the Yap app only: it imports SQLite3 and Network and holds message keys, and nothing of it
        // is anywhere an extension can read.
        .library(
            name: "YapMesh",
            targets: ["YapMesh"]
        ),
        // Draws the day cards: Glimpse, Postcard and Day Sheet. Linked by the Yap app only: an extension
        // has no use for it, and the keyboard no room.
        .library(
            name: "YapCards",
            targets: ["YapCards"]
        ),
        // Spaces, Dimensions and the Table Session. Linked by the Yap app only, like Chats, over whose links
        // the table talks. What draws a Space (RealityKit, ARKit) is in the app and not in here.
        .library(
            name: "YapSpaces",
            targets: ["YapSpaces"]
        ),
        // What's New release history: linked by the Yap app only so release changelog bumps
        // never recompile YapCore or any extension target.
        .library(
            name: "YapChangelog",
            targets: ["YapChangelog"]
        )
    ],
    targets: [
        .target(
            name: "YapCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapVision",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapTelemetry",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapSemantics",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapTrace",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapSearch",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapMesh",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapCards",
            dependencies: ["YapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapSpaces",
            dependencies: ["YapCore", "YapMesh"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "YapChangelog",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "YapCoreTests",
            dependencies: ["YapCore", "YapVision", "YapTelemetry", "YapSemantics", "YapTrace", "YapSearch", "YapMesh", "YapCards", "YapSpaces", "YapChangelog"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
