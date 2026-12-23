import Foundation

// What sets and presets add to the saved settings, in a file of its own in the shared store.

public extension YapSharedStore {
    static let settingsTuningKey = "yap.shared.settingsTuning.v1"

    private static let settingsTuningFile = "\(settingsTuningKey).json"

    /// `nil` until some were saved: `YapSettingsState` then works them out from the settings in
    /// effect, so that nothing changes.
    func loadSettingsTuning() -> YapSettingsTuning? {
        guard let data = try? readFile(named: Self.settingsTuningFile) else { return nil }
        return try? JSONDecoder().decode(YapSettingsTuning.self, from: data)
    }

    /// Haptic Strength as Settings shows it, for the keyboard. Standard until any tuning was
    /// saved, which is how the keyboard felt before there was a choice.
    func loadHapticStrength() -> YapKeyboardHapticProfile {
        guard let tuning = loadSettingsTuning() else { return .defaultProfile }
        return YapSettingsState(settings: loadSettings(), keyboard: .default, tuning: tuning).hapticStrength
    }

    /// Tells the keyboard (`keyboardPreferencesChanged`), and returns whether it was written.
    @discardableResult
    func saveSettingsTuning(_ tuning: YapSettingsTuning) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try writeFile(encoder.encode(tuning), named: Self.settingsTuningFile)
            postIfNotifying(.keyboardPreferencesChanged)
            return true
        } catch {
            return false
        }
    }
}
