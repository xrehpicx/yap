import AppIntents
import YapCore

/// "Scan Text": opens Yap's camera on Scan, ready to read what is in front of it. For Shortcuts,
/// Spotlight and the Action Button.
struct YapScanTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan Text"
    static let description = IntentDescription(
        "Opens the camera to read text and codes. Tap one to copy it or to leave it for your keyboard. Nothing is saved.",
        categoryName: "Capture"
    )
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        YapCameraLaunchRequests.shared.open(.scan)
        return .result()
    }
}
