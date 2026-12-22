import Foundation

/// The settings of the trail, the haptics and the layout, in one value and in a file of
/// their own beside `YapKeyboardPreferences`. Decoding is tolerant: what is missing, or
/// cannot be read, is its default without costing the others.
public struct YapKeyboardPowerPackPreferences: Codable, Equatable, Sendable {
    public var glideTrail: YapGlideTrailStyle
    public var hapticProfile: YapPowerPackHapticProfile
    public var ergonomics: YapKeyboardErgonomics
    /// The address offered in email fields. `nil` until the user gives one.
    public var savedEmail: String?

    public static let `default` = YapKeyboardPowerPackPreferences()

    public init(
        glideTrail: YapGlideTrailStyle = .default,
        hapticProfile: YapPowerPackHapticProfile = .defaultProfile,
        ergonomics: YapKeyboardErgonomics = .default,
        savedEmail: String? = nil
    ) {
        self.glideTrail = glideTrail
        self.hapticProfile = hapticProfile
        self.ergonomics = ergonomics
        self.savedEmail = savedEmail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        glideTrail = (try? c.decodeIfPresent(YapGlideTrailStyle.self, forKey: .glideTrail)) ?? .default
        hapticProfile = (try? c.decodeIfPresent(YapPowerPackHapticProfile.self, forKey: .hapticProfile)) ?? .defaultProfile
        ergonomics = (try? c.decodeIfPresent(YapKeyboardErgonomics.self, forKey: .ergonomics)) ?? .default
        savedEmail = (try? c.decodeIfPresent(String.self, forKey: .savedEmail)) ?? nil
    }
}

public extension YapSharedStore {
    private var powerPackFile: YapProtectedJSONFile<YapKeyboardPowerPackPreferences> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: YapEmojiRecentsStore.folderName),
            name: "preferences.json", maximumBytes: 64 * 1_024
        )
    }

    /// The defaults before any were saved, and when they cannot be read.
    func loadKeyboardPowerPackPreferences() -> YapKeyboardPowerPackPreferences {
        ((try? powerPackFile.load()) ?? nil) ?? .default
    }

    /// Reads, changes and saves in one step, and tells the keyboard
    /// (`keyboardPreferencesChanged`). Throws a `YapDrawerStorageError` when it was not kept,
    /// which is also so when there are some that cannot be read: see
    /// `resetKeyboardPowerPackPreferences`.
    @discardableResult
    func updateKeyboardPowerPackPreferences(
        _ change: (inout YapKeyboardPowerPackPreferences) -> Void
    ) throws -> YapKeyboardPowerPackPreferences {
        let saved = try powerPackFile.update(default: .default, change)
        postIfNotifying(.keyboardPreferencesChanged)
        return saved
    }

    /// Back to the defaults, also from a file that cannot be read.
    func resetKeyboardPowerPackPreferences() throws {
        try powerPackFile.reset { $0 = .default }
        postIfNotifying(.keyboardPreferencesChanged)
    }
}
