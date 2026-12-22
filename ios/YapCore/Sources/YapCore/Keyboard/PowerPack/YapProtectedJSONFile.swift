import Foundation

/// Why something the keyboard's drawers keep could not be read or kept.
public enum YapDrawerStorageError: Error, Equatable, Sendable {
    /// The file is there and cannot be read: the iPhone has not been unlocked since it
    /// started, say. Nothing is written over it.
    case unreadable
    /// The disk would not take the file, or would not keep it protected.
    case notSaved
}

/// One value in one JSON file, encrypted until the iPhone is first unlocked after it starts
/// (`completeUntilFirstUserAuthentication`). It is protected or not there at all: a file
/// that cannot be put in that class is deleted again, as a meeting's audio is.
///
/// A change reads the file first, so what the app wrote is not lost to the keyboard's copy.
/// Within a process changes wait for each other. Between the app and the keyboard nothing
/// is locked: iOS ends an app that is suspended with a lock on a shared file, and the two
/// are not used at the same moment.
struct YapProtectedJSONFile<Value: Codable & Sendable>: Sendable {
    let url: URL
    private let protector: YapFileProtector
    private let isExcludedFromBackup: Bool

    /// - Parameter isExcludedFromBackup: keeps the folder the file is in out of backups.
    init(url: URL, protector: YapFileProtector = .disk, isExcludedFromBackup: Bool = false) {
        self.url = url
        self.protector = protector
        self.isExcludedFromBackup = isExcludedFromBackup
    }

    /// `nil` when there is no file, or none that makes sense. Throws `unreadable` when there
    /// is one and it cannot be opened.
    func load() throws -> Value? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw YapDrawerStorageError.unreadable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(Value.self, from: data)
    }

    /// Reads, changes and writes in one step, and returns the value as it is now. Nothing is
    /// written when the change leaves it as it was, or throws.
    @discardableResult
    func update(default initial: Value, _ change: (inout Value) throws -> Void) throws -> Value where Value: Equatable {
        try yapDrawerFilesLock.withLock {
            let stored = try load()
            var value = stored ?? initial
            try change(&value)
            if value != stored { try write(value) }
            return value
        }
    }

    private func write(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(value) else { throw YapDrawerStorageError.notSaved }
        try YapProtectedFiles.write(data, to: url, protector: protector, isExcludedFromBackup: isExcludedFromBackup)
    }
}

/// One at a time across every drawer store in the process.
private let yapDrawerFilesLock = NSLock()

enum YapProtectedFiles {
    /// Writes a file that is protected from its first byte, and makes its folder. Throws
    /// `notSaved`, with nothing left behind that is not protected.
    static func write(
        _ data: Data, to url: URL, protector: YapFileProtector, isExcludedFromBackup: Bool = false
    ) throws {
        var folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.protectionKey: YapMeetingAudioStore.protection]
            )
            if isExcludedFromBackup {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
            }
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw YapDrawerStorageError.notSaved
        }
        if !protector.isProtected(url) { try? protector.protect(url) }
        guard protector.isProtected(url) else {
            try? FileManager.default.removeItem(at: url)
            throw YapDrawerStorageError.notSaved
        }
    }
}
