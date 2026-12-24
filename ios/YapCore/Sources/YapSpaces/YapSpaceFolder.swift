import Foundation
import YapCore

// Not on the Mac, which has another way of keeping a private folder (`SpaceFolder`).

/// The files of Spaces in the app's own container, where no extension can read them: sealed, not in a backup, and
/// closed while the iPhone is locked.
public struct YapSpaceFolder: YapSpaceFiling {
    private let directory: URL

    /// - Parameter directory: the folder that is made for it, in the app's own Application Support.
    public init(directory: URL) { self.directory = directory }

    public func read(_ name: String) throws -> Data? { try YapPrivateFolder.open(directory)?.read(name) }

    public func write(_ data: Data, _ name: String) throws {
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapSpaces.Failure.unreadable }
        try folder.excludeFromBackup()
        try folder.write(data, to: name, protection: .unlessOpen)
    }

    public func remove(_ name: String) throws { try YapPrivateFolder.open(directory)?.remove(name) }
    public func names() throws -> [String] { try YapPrivateFolder.open(directory)?.names() ?? [] }
}
