import Foundation

/// What the drawers read of a `YapSharedStore`'s own files. The store puts its defaults, or
/// an older copy in `UserDefaults`, in the place of a file it cannot read, with Privacy Lock on.
/// That is right for settings and wrong here: an old copy of what was said is not what was said.
///
/// So these are read from the files alone, and a file that cannot be read, is too large or
/// makes no sense is an error. Nothing is written.
struct YapDrawerSharedFiles {
    /// Far more than Yap writes, and little enough for the keyboard to hold.
    static let maximumBytes = 4 * 1_024 * 1_024

    // As `YapSharedStore` names them.
    static let settingsName = "yap.shared.settings.v1.json"
    static let historyName = "yap.shared.history.v1.json"
    static let syncStateName = "yap.shared.syncState.v1.json"
    static let turnsName = "yap.shared.turns.v1.json"
    static let bookmarksName = "yap.shared.bookmarks.v1.json"
    static let vibesName = "yap.shared.vibes.v1.json"

    let store: YapSharedStore

    /// The settings, and `nil` with Privacy Lock on or when there is no telling whether it is.
    func unlockedSettings() -> YapSettings? {
        do {
            if let settings = try value(YapSettings.self, in: Self.settingsName) {
                // The store has the last word: it is stricter about what counts as unlocked.
                return settings.privacyLockEnabled || store.loadPrivacyLockEnabled() ? nil : settings
            }
        } catch {
            return nil
        }
        // Never saved, or saved when the disk would not take the file: the store knows then
        // whether Privacy Lock is on. No more than that is taken from its copy.
        return store.loadPrivacyLockEnabled() ? nil : YapSettings()
    }

    var isPrivacyLocked: Bool { unlockedSettings() == nil }

    /// How often Privacy Lock was on so far, while it is off. `nil` when it is on or there is
    /// no telling. The same answer twice means that it was not on in between either.
    func unlockedGeneration() -> UInt64? {
        guard !isPrivacyLocked else { return nil }
        // Asked last, and of every copy there is: this one read is both answers.
        switch store.savedPrivacyLock() {
        case .neverSaved: return 0
        case .off(let generation): return generation
        case .onOrUnknown: return nil
        }
    }

    /// Empty when nothing was dictated yet.
    func history() throws -> [YapDictationItem] {
        try value([YapDictationItem].self, in: Self.historyName) ?? []
    }

    /// Everything heard in Ambient Listening and in meetings, as it is kept.
    func turns() throws -> [YapTranscriptTurn] {
        try value([YapTranscriptTurn].self, in: Self.turnsName) ?? []
    }

    func bookmarks() throws -> [YapMomentBookmark] {
        try value([YapMomentBookmark].self, in: Self.bookmarksName) ?? []
    }

    /// The Vibes the paired Mac last sent, which say what of its is locked. `nil` when it has
    /// sent none.
    func vibes() throws -> YapVibesSnapshot? {
        try value(YapVibesSnapshot.self, in: Self.vibesName)
    }

    /// Only a name to show, so `nil` when it cannot be read. `loadSyncState` would write a
    /// new state in the place of one it cannot read.
    func macName() -> String? {
        struct State: Decodable { var macName: String? }
        return ((try? value(State.self, in: Self.syncStateName)) ?? nil)?.macName
    }

    /// The pairing as Yap last saved it. `nil` when there is none, or it cannot be read.
    func syncState() -> YapSyncState? {
        (try? value(YapSyncState.self, in: Self.syncStateName)) ?? nil
    }

    private func value<Value: Decodable>(_ type: Value.Type, in name: String) throws -> Value? {
        try autoreleasepool {
            guard let folder = try YapDrawerFolder.descriptor(of: store.containerURL) else { return nil }
            defer { close(folder) }
            let directory = YapDrawerDirectory(descriptor: folder, protector: .disk)
            guard let data = try directory.data(of: name, maximumBytes: Self.maximumBytes) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                return try decoder.decode(type, from: data)
            } catch {
                throw YapDrawerStorageError.corrupt
            }
        }
    }
}
