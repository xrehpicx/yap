import Foundation

/// Whether Privacy Lock is off, for what Eyes-Free keeps or reads of the user's: Pocket drafts, a
/// copied message, and what Ambient heard.
///
/// Off only when the settings file is there and says so, and the copy in the defaults does not say
/// anything else. No file, one that cannot be read, or two copies that disagree are all a lock that
/// is on. It is read from the disk every time.
public struct YapEyesFreeLock: Sendable {
    private let store: YapSharedStore

    public init(store: YapSharedStore) {
        self.store = store
    }

    public var isConfirmedOff: Bool { generation != nil }

    /// No settings were ever saved, so nothing says that the lock is on either. It counts as on, and
    /// the user can be asked.
    public var wasNeverSaved: Bool { store.savedPrivacyLock() == .neverSaved }

    /// How often the lock was on so far, while it is off. The same number twice means that it was
    /// not on in between. `nil` while it is on, or nobody can tell.
    var generation: UInt64? {
        guard hasSettingsFile, case .off(let generation) = store.savedPrivacyLock() else { return nil }
        return generation
    }

    private var hasSettingsFile: Bool {
        guard let folder = (try? YapDrawerFolder.descriptor(of: store.containerURL)) ?? nil else { return false }
        defer { close(folder) }
        return YapDrawerDirectory(descriptor: folder, protector: .disk).hasFile(YapDrawerSharedFiles.settingsName)
    }
}
