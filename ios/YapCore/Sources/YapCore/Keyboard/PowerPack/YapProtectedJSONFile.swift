import Foundation

/// One value in one JSON file of a `YapDrawerFolder`, which cannot be opened while the
/// iPhone is locked (`completeUnlessOpen`). It is protected or not there at all.
///
/// A change reads the file, changes the value and writes it with the folder's lock held, so
/// that neither Yap nor the keyboard loses what the other wrote. A file that is there and
/// cannot be read, is too large or makes no sense is an error, never an empty value: a
/// change would write over it.
struct YapProtectedJSONFile<Value: Codable & Sendable>: Sendable {
    let folder: YapDrawerFolder
    let name: String
    /// The most that is read into memory, and the most that is written.
    let maximumBytes: Int

    var url: URL { folder.url.appendingPathComponent(name, isDirectory: false) }

    // MARK: On its own

    /// `nil` when there is no file. Throws a `YapDrawerStorageError` when there is one that
    /// cannot be used.
    func load() throws -> Value? {
        try load { $0 }
    }

    /// Hands the value to `use` before the folder's lock is let go of.
    func load<Result>(_ use: (Value) -> Result) throws -> Result? {
        try folder.withLock(creating: false) { try value(in: $0).map(use) } ?? nil
    }

    /// Reads, changes and writes in one step, and returns the value as it is now. Nothing is
    /// written when the change leaves it as it was, or throws.
    @discardableResult
    func update(default initial: Value, _ change: (inout Value) throws -> Void) throws -> Value where Value: Equatable {
        let updated = try folder.withLock(creating: true) { directory in
            let stored = try value(in: directory) ?? initial
            var value = stored
            try change(&value)
            if value != stored { try save(value, in: directory) }
            return value
        }
        guard let updated else { throw YapDrawerStorageError.notSaved }
        return updated
    }

    /// For a user who asked for what is in it to go: `change` is made where the file can be
    /// used, and where it cannot, or the disk will not take the change, the file is deleted.
    func reset(_ change: (inout Value) -> Void) throws {
        _ = try folder.withLock(creating: false) { directory in
            directory.removeUnfinished()
            do {
                guard var value = try value(in: directory) else { return }
                change(&value)
                try save(value, in: directory)
            } catch {
                try directory.remove(name)
            }
        }
    }

    // MARK: With the folder's lock held

    func value(in directory: YapDrawerDirectory) throws -> Value? {
        guard let data = try directory.data(of: name, maximumBytes: maximumBytes) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            return try decoder.decode(Value.self, from: data)
        } catch {
            throw YapDrawerStorageError.corrupt
        }
    }

    func save(_ value: Value, in directory: YapDrawerDirectory) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { throw YapDrawerStorageError.notSaved }
        // One it would refuse to read again.
        guard data.count <= maximumBytes else { throw YapDrawerStorageError.oversized }
        try directory.save(data, as: name)
    }
}
