import AppIntents
import YapCore

/// "Dictate to Pocket": opens the Pocket listening, for the Action Button or a shortcut. Asked for
/// again while it listens, it finishes.
///
/// Refused unless Privacy Lock is known to be off, and the refusal says nothing of what is in it.
struct YapDictateToPocketIntent: AppIntent {
    static let title: LocalizedStringResource = "Dictate to Pocket"
    static let description = IntentDescription(
        "Opens the app and listens for a draft to use later. It is kept on this device, and isn't copied or added to your history.",
        categoryName: "Dictation"
    )
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        do {
            try await YapPocketService.shared.openAndDictate()
        } catch {
            throw YapShortcutsIntentError(reason: error as? YapShortcutsRefusal ?? .failed)
        }
        return .result()
    }
}
