import Foundation

/// Something the voice engines leave in the App Group for the other process to read. All of
/// it is what somebody said or selected, so all of it expires.
public protocol YapVoiceMagicSnapshot: Codable, Sendable {
    static var fileName: String { get }
    /// A larger file is neither written nor read.
    static var maximumFileBytes: Int { get }
    func isExpired(now: Date) -> Bool
    /// The same with less in it, for when it came out over `maximumFileBytes`. `nil` when it
    /// cannot be made smaller.
    func reduced() -> Self?
}

public extension YapVoiceMagicSnapshot {
    func reduced() -> Self? { nil }
}

/// One snapshot, in one file of the App Group.
///
/// The file is written whole or not at all, and is encrypted until the iPhone is unlocked
/// for the first time after it starts. With Privacy Lock on nothing is read or written, and
/// a file that is there is deleted; so is one that has expired. It is never mirrored to
/// `UserDefaults` and nothing here logs.
public struct YapVoiceMagicStore<Snapshot: YapVoiceMagicSnapshot>: Sendable {
    public let fileURL: URL

    public init(containerURL: URL) {
        fileURL = containerURL.appendingPathComponent(Snapshot.fileName, isDirectory: false)
    }

    public init(store: YapSharedStore = .shared) {
        self.init(containerURL: store.containerURL)
    }

    /// Returns whether the snapshot can be read back. When it cannot, what was there before
    /// is gone too: an old dictation must not pass for the new one.
    @discardableResult
    public func save(_ snapshot: Snapshot, isPrivacyLocked: Bool, now: Date = Date()) -> Bool {
        guard !isPrivacyLocked, !snapshot.isExpired(now: now), let data = Self.encoded(snapshot) else {
            clear()
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            clear()
            return false
        }
        // What was said stays on this iPhone.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = fileURL
        try? file.setResourceValues(values)
        return true
    }

    public func load(isPrivacyLocked: Bool, now: Date = Date()) -> Snapshot? {
        guard !isPrivacyLocked else {
            clear()
            return nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? Int ?? 0
        guard size <= Snapshot.maximumFileBytes, let data = try? Data(contentsOf: fileURL) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        guard !snapshot.isExpired(now: now) else {
            // Unless the app has just written a new one in its place.
            if (try? Data(contentsOf: fileURL)) == data { clear() }
            return nil
        }
        return snapshot
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func encoded(_ snapshot: Snapshot) -> Data? {
        var snapshot = snapshot
        while let data = try? JSONEncoder().encode(snapshot) {
            if data.count <= Snapshot.maximumFileBytes { return data }
            guard let smaller = snapshot.reduced() else { return nil }
            snapshot = smaller
        }
        return nil
    }
}

public enum YapVoiceMagicStorage {
    /// Deletes everything the voice engines keep in the App Group. Call it the moment Privacy
    /// Lock comes on, and when the keyboard is reset.
    public static func clearAll(containerURL: URL) {
        YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: containerURL).clear()
        YapVoiceMagicStore<YapHeardPhraseIndex>(containerURL: containerURL).clear()
        YapVoiceMagicStore<YapReachSelectionPayload>(containerURL: containerURL).clear()
    }

    public static func clearAll(in store: YapSharedStore = .shared) {
        clearAll(containerURL: store.containerURL)
    }
}
