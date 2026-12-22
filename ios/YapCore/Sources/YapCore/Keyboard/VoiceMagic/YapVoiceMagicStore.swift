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
///
/// Beside it is a stamp, a new one every time the snapshot is cleared. A snapshot carries the
/// stamp it was written under and is read only while that is still the one there. So one that
/// could not be deleted, or that the other process was still writing when Privacy Lock came
/// on, is not read after the lock goes off. Without a stamp that can be read nothing is.
public struct YapVoiceMagicStore<Snapshot: YapVoiceMagicSnapshot>: Sendable {
    public let fileURL: URL
    let stampURL: URL

    public init(containerURL: URL) {
        fileURL = containerURL.appendingPathComponent(Snapshot.fileName, isDirectory: false)
        stampURL = fileURL.appendingPathExtension("stamp")
    }

    public init(store: YapSharedStore = .shared) {
        self.init(containerURL: store.containerURL)
    }

    /// Returns whether the snapshot can be read back. When it cannot, what was there before
    /// is cleared too: an old dictation must not pass for the new one.
    @discardableResult
    public func save(_ snapshot: Snapshot, isPrivacyLocked: Bool, now: Date = Date()) -> Bool {
        guard !isPrivacyLocked, !snapshot.isExpired(now: now) else {
            _ = clear()
            return false
        }
        do {
            // Before anything else, so that a clear from here on is one this file is older than.
            let stamp = try readStamp() ?? makeFirstStamp()
            guard let data = Self.encoded(snapshot, stamp: stamp) else {
                _ = clear()
                return false
            }
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            guard try readStamp() == stamp else {
                _ = removeSnapshot()
                return false
            }
        } catch {
            _ = clear()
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
            // The keyboard asks often, and there is seldom anything left to clear.
            if FileManager.default.fileExists(atPath: fileURL.path) { _ = clear() }
            return nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? Int ?? 0
        guard size <= Snapshot.maximumFileBytes, let data = try? Data(contentsOf: fileURL) else { return nil }
        guard let kept = try? JSONDecoder().decode(YapStampedSnapshot<Snapshot>.self, from: data) else { return nil }
        // Read after the file: a clear in between counts.
        guard let stamp = try? readStamp(), stamp == kept.stamp else { return nil }
        guard !kept.snapshot.isExpired(now: now) else {
            // Unless the app has just written a new one in its place.
            if (try? Data(contentsOf: fileURL)) == data { _ = removeSnapshot() }
            return nil
        }
        return kept.snapshot
    }

    /// Makes what is there unreadable for good, then deletes it. A stamp that is damaged is
    /// replaced.
    ///
    /// `false` when either could not be done: try again, and until it is `true` do not take
    /// what was there to be gone.
    public func clear() -> Bool {
        let isStamped = (try? renewStamp()) != nil
        // Whether or not that worked.
        let isRemoved = removeSnapshot()
        return isStamped && isRemoved
    }

    private func removeSnapshot() -> Bool {
        do {
            try FileManager.default.removeItem(at: fileURL)
            return true
        } catch CocoaError.fileNoSuchFile {
            return true
        } catch {
            // It cannot be deleted, but it may still be possible to empty it.
            if let file = try? FileHandle(forWritingTo: fileURL) {
                try? file.truncate(atOffset: 0)
                try? file.close()
            }
            return false
        }
    }

    // MARK: The Stamp

    /// `nil` when there is none yet. Throws when there is one and it cannot be made out.
    private func readStamp() throws -> UUID? {
        let data: Data
        do {
            data = try Data(contentsOf: stampURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let stamp = UUID(uuidString: String(decoding: data, as: UTF8.self)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return stamp
    }

    /// Throws when there is one by now: something was cleared since this save began, and a stamp
    /// put over that one would undo it.
    func makeFirstStamp() throws -> UUID {
        let stamp = UUID()
        try FileManager.default.createDirectory(at: stampURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(stamp.uuidString.utf8).write(to: stampURL, options: [.withoutOverwriting, .noFileProtection])
        return stamp
    }

    /// Never one that was used before, which a count would be if two processes cleared at once
    /// or the last count could not be read.
    @discardableResult
    private func renewStamp() throws -> UUID {
        let stamp = UUID()
        try FileManager.default.createDirectory(at: stampURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // It says nothing about anybody, and has to be writable however locked the iPhone is.
        try Data(stamp.uuidString.utf8).write(to: stampURL, options: [.atomic, .noFileProtection])
        return stamp
    }

    private static func encoded(_ snapshot: Snapshot, stamp: UUID) -> Data? {
        var snapshot = snapshot
        while let data = try? JSONEncoder().encode(YapStampedSnapshot(stamp: stamp, snapshot: snapshot)) {
            if data.count <= Snapshot.maximumFileBytes { return data }
            guard let smaller = snapshot.reduced() else { return nil }
            snapshot = smaller
        }
        return nil
    }
}

/// What is in the file.
private struct YapStampedSnapshot<Snapshot: YapVoiceMagicSnapshot>: Codable {
    var stamp: UUID
    var snapshot: Snapshot
}

public enum YapVoiceMagicStorage {
    /// Clears everything the voice engines keep in the App Group. Call it the moment Privacy
    /// Lock comes on, and when the keyboard is reset.
    ///
    /// `false` when any of it could not be cleared; the rest was. Call it again, before the
    /// lock goes off at the latest.
    public static func clearAll(containerURL: URL) -> Bool {
        let results = [
            YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: containerURL).clear(),
            YapVoiceMagicStore<YapHeardPhraseIndex>(containerURL: containerURL).clear(),
            YapVoiceMagicStore<YapReachSelectionPayload>(containerURL: containerURL).clear()
        ]
        return !results.contains(false)
    }

    public static func clearAll(in store: YapSharedStore = .shared) -> Bool {
        clearAll(containerURL: store.containerURL)
    }
}
