import Foundation

/// The settings of the trail and the layout, in one value and in a file of
/// their own beside `YapKeyboardPreferences`. Decoding is tolerant: what is missing, or
/// cannot be read, is its default without costing the others.
public struct YapKeyboardPowerPackPreferences: Codable, Equatable, Sendable {
    public var glideTrail: YapGlideTrailStyle
    /// The trail is the theme's own (`YapKeyboardTheme.signatureTrail`). Off once the user has
    /// changed anything about it.
    public var trailFollowsTheme: Bool
    public var ergonomics: YapKeyboardErgonomics
    /// The address offered in email fields. `nil` until the user gives one.
    public var savedEmail: String?

    public static let `default` = YapKeyboardPowerPackPreferences()

    public init(
        glideTrail: YapGlideTrailStyle = .default,
        trailFollowsTheme: Bool? = nil,
        ergonomics: YapKeyboardErgonomics = .default,
        savedEmail: String? = nil
    ) {
        self.glideTrail = glideTrail
        self.trailFollowsTheme = trailFollowsTheme ?? Self.isUntouched(glideTrail)
        self.ergonomics = ergonomics
        self.savedEmail = savedEmail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let trail = (try? c.decodeIfPresent(YapGlideTrailStyle.self, forKey: .glideTrail)) ?? .default
        glideTrail = trail
        trailFollowsTheme = c.value(.trailFollowsTheme, or: Self.isUntouched(trail))
        ergonomics = (try? c.decodeIfPresent(YapKeyboardErgonomics.self, forKey: .ergonomics)) ?? .default
        savedEmail = (try? c.decodeIfPresent(String.self, forKey: .savedEmail)) ?? nil
    }

    /// Saved before a theme had a trail: someone who never chose a shape, a width or how it
    /// fades follows the theme, and someone who did keeps theirs. The color is a choice of its
    /// own, and says nothing here.
    private static func isUntouched(_ trail: YapGlideTrailStyle) -> Bool {
        let usual = YapGlideTrailStyle.default
        return trail.shape == usual.shape && trail.width == usual.width && trail.physics == usual.physics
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
