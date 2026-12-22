import Foundation

// Yap Keyboard's own settings in the shared store. In a file of its own, with its own file
// in the container, so nothing in `YapSharedStore.swift` has to change for it beyond the
// Darwin notification's name.

/// One at a time across every store in the process: a save reads what is there first.
private let keyboardPreferencesLock = NSLock()

public extension YapSharedStore {
    /// The key the preferences are kept under: `<key>.json` in the container, and the same
    /// key in the App Group's defaults.
    static let keyboardPreferencesKey = "yap.shared.keyboardPreferences.v1"

    private var keyboardPreferencesFileURL: URL {
        containerURL.appendingPathComponent("\(Self.keyboardPreferencesKey).json")
    }

    /// The App Group's defaults, where there is an App Group. A second copy for a process
    /// that cannot read the file.
    private var keyboardPreferencesDefaults: UserDefaults? {
        isUsingAppGroupContainer ? UserDefaults(suiteName: appGroupID) : nil
    }

    private static func makeKeyboardPreferencesDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func makeKeyboardPreferencesEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private func loadKeyboardPreferencesUnlocked() -> YapKeyboardPreferences? {
        let decoder = Self.makeKeyboardPreferencesDecoder()
        if let data = try? readFile(named: keyboardPreferencesFileURL.lastPathComponent),
           let decoded = try? decoder.decode(YapKeyboardPreferences.self, from: data) {
            return decoded
        }
        if let data = keyboardPreferencesDefaults?.data(forKey: Self.keyboardPreferencesKey),
           let decoded = try? decoder.decode(YapKeyboardPreferences.self, from: data) {
            return decoded
        }
        return nil
    }

    @discardableResult
    private func saveKeyboardPreferencesUnlocked(_ preferences: YapKeyboardPreferences) -> Bool {
        guard let data = try? Self.makeKeyboardPreferencesEncoder().encode(preferences) else { return false }
        var isWritten = true
        do {
            try writeFile(data, named: keyboardPreferencesFileURL.lastPathComponent)
        } catch {
            isWritten = false
        }
        if let defaults = keyboardPreferencesDefaults {
            defaults.set(data, forKey: Self.keyboardPreferencesKey)
            return true
        }
        return isWritten
    }

    /// Yap Keyboard's settings. Before any were saved these are the defaults, with
    /// "Auto-Listen on Keyboard Open" taken from the setting older builds kept in
    /// `YapSettings`, so updating does not change what the keyboard does.
    ///
    /// - Parameter fallbackSettings: the `YapSettings` the caller has just read, used for
    ///   that older setting in place of reading them from disk again. Yap Keyboard reads
    ///   both as it launches, and on a fresh install decoded `YapSettings` twice before its
    ///   first frame. `nil` reads them here, and only when no preferences were saved.
    func loadKeyboardPreferences(fallbackSettings: YapSettings? = nil) -> YapKeyboardPreferences {
        keyboardPreferencesLock.lock()
        let stored = loadKeyboardPreferencesUnlocked()
        keyboardPreferencesLock.unlock()
        if let stored { return stored }
        var preferences = YapKeyboardPreferences.default
        preferences.autoListenOnKeyboardOpen = (fallbackSettings ?? loadSettings()).autoListenOnKeyboardAppear
        return preferences
    }

    /// Saves the preferences and tells the keyboard (`keyboardPreferencesChanged`). The
    /// auto-listen switch is written through to `YapSettings` as well, which is where the
    /// keyboard read it before these existed, so the two never disagree. Returns whether the
    /// preferences can be read back.
    @discardableResult
    func saveKeyboardPreferences(_ preferences: YapKeyboardPreferences) -> Bool {
        keyboardPreferencesLock.lock()
        let isSaved = saveKeyboardPreferencesUnlocked(preferences)
        keyboardPreferencesLock.unlock()

        var settings = loadSettings()
        if settings.autoListenOnKeyboardAppear != preferences.autoListenOnKeyboardOpen {
            settings.autoListenOnKeyboardAppear = preferences.autoListenOnKeyboardOpen
            saveSettings(settings)
        }
        postIfNotifying(.keyboardPreferencesChanged)
        return isSaved
    }

    /// Reads, changes and saves in one step; nothing is written or posted when the change
    /// leaves them as they were. Returns the preferences as they now are.
    @discardableResult
    func updateKeyboardPreferences(_ change: (inout YapKeyboardPreferences) -> Void) -> YapKeyboardPreferences {
        var preferences = loadKeyboardPreferences()
        let before = preferences
        change(&preferences)
        if preferences != before {
            saveKeyboardPreferences(preferences)
        }
        return preferences
    }

    /// "Reset Keyboard Dictionary": moves `dictionaryResetGeneration` on and tells the
    /// keyboard, which forgets the words and suppressions it has learned when it sees a
    /// generation ahead of the one it last acted on. Every setting stays as it is. Returns
    /// what was saved.
    @discardableResult
    func resetKeyboardLearning(now: Date = Date()) -> YapKeyboardPreferences {
        let next = loadKeyboardPreferences().resettingDictionary(now: now)
        saveKeyboardPreferences(next)
        return next
    }

    /// "Reset Keyboard Settings": every setting back to its default. What the keyboard has
    /// learned is not touched. Returns what was saved.
    @discardableResult
    func resetKeyboardPreferences() -> YapKeyboardPreferences {
        let next = loadKeyboardPreferences().resettingSettings()
        saveKeyboardPreferences(next)
        return next
    }
}
