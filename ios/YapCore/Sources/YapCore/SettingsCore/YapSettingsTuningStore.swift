import Foundation

// What sets and presets add to the saved settings, in a file of its own in the shared store.

public extension YapSharedStore {
    static let settingsTuningKey = "yap.shared.settingsTuning.v1"

    private var settingsTuningFileURL: URL {
        containerURL.appendingPathComponent("\(Self.settingsTuningKey).json")
    }

    /// `nil` until some were saved: `YapSettingsState` then works them out from the settings in
    /// effect, so that nothing changes.
    func loadSettingsTuning() -> YapSettingsTuning? {
        guard let data = try? Data(contentsOf: settingsTuningFileURL) else { return nil }
        return try? JSONDecoder().decode(YapSettingsTuning.self, from: data)
    }

    /// Returns whether it was written.
    @discardableResult
    func saveSettingsTuning(_ tuning: YapSettingsTuning) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
            try encoder.encode(tuning).write(to: settingsTuningFileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
